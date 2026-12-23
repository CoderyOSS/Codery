//! Integration: per-project agent scoping (item 002). An agent token with
//! `agent_grants` rows is scoped to exactly those repos — a push anywhere
//! else is denied at the gate before any upstream receive-pack call, with
//! the deny audited under a scoping basis. Unscoped agents keep the
//! machine-wide behavior; reads (ls-remote) are never scoped (GATE-002).

use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use wiremock::matchers::{method, path, query_param};
use wiremock::{Mock, MockServer, ResponseTemplate};

use gate::approval::{ApprovalOutcome, StubBackend};
use gate::audit::Audit;
use gate::github::GitHubPlatform;
use gate::gitproxy::GitDeps;
use gate::policy::{PolicyEngine, PolicyFile};
use gate::routes::{router, GateState};
use gate::state::State as DbState;
use gate::tokens::TokenStore;

const MACHINE_LOGIN: &str = "gate-machine";
const MACHINE_TOKEN: &str = "test-machine-token";
const SCOPED: &str = "scoped-agent";
const FREE: &str = "free-agent";
const OWNER: &str = "octo";
const GRANTED: &str = "hello";
const OTHER: &str = "other";

const APPROVAL_TIMEOUT: Duration = Duration::from_secs(3);

const POLICY: &str = "\
[defaults]
push = \"allow\"
force-push = \"approve\"
branch-delete = \"approve\"
tag-delete = \"approve\"
";

/// One pkt-line: 4 lowercase-hex length bytes then the payload.
fn pkt(payload: &str) -> Vec<u8> {
    let mut raw = format!("{:04x}", 4 + payload.len()).into_bytes();
    raw.extend_from_slice(payload.as_bytes());
    raw
}

fn flush() -> Vec<u8> {
    b"0000".to_vec()
}

struct Gate {
    port: u16,
    scoped_token: String,
    free_token: String,
    upstream: MockServer,
    audit_path: PathBuf,
    dir: PathBuf,
}

impl Drop for Gate {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

impl Gate {
    fn credentialed_url(&self, token: &str, repo: &str) -> String {
        format!(
            "http://{SCOPED}:{token}@127.0.0.1:{}/git/{OWNER}/{repo}.git",
            self.port
        )
    }

    fn audit_lines(&self) -> Vec<serde_json::Value> {
        let contents = std::fs::read_to_string(&self.audit_path).unwrap();
        contents
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect()
    }

    fn push_audit(&self) -> Vec<serde_json::Value> {
        self.audit_lines()
            .into_iter()
            .filter(|l| l["action"] == "git.receive-pack")
            .collect()
    }

    async fn upstream_requests(&self) -> Vec<wiremock::Request> {
        self.upstream.received_requests().await.unwrap()
    }
}

/// Smart-HTTP v0 ref advertisement with `refs` advertised (capabilities
/// ride the first line). `service` distinguishes receive from upload.
fn advertisement(service: &str, refs: &[(&str, &str)]) -> Vec<u8> {
    let mut b = pkt(&format!("# service={service}\n"));
    b.extend_from_slice(&flush());
    for (i, (name, sha)) in refs.iter().enumerate() {
        if i == 0 {
            b.extend(pkt(&format!(
                "{sha} {name}\0report-status delete-refs ofs-delta object-format=sha1 agent=gate-test\n"
            )));
        } else {
            b.extend(pkt(&format!("{sha} {name}\n")));
        }
    }
    b.extend_from_slice(&flush());
    b
}

/// Minimal valid report-status result.
fn report_status_ok(refname: &str) -> Vec<u8> {
    let mut b = pkt("unpack ok\n");
    b.extend(pkt(&format!("ok {refname}\n")));
    b.extend_from_slice(&flush());
    b
}

/// Mount the upstream receive-pack flow for one repo: advertisement at
/// `remote_sha` (the local repo's parent — a fast-forward pair) plus a POST
/// that reports success.
async fn mount_receive_repo(gate: &Gate, repo: &str, remote_sha: &str) {
    Mock::given(method("GET"))
        .and(path(format!("/{OWNER}/{repo}.git/info/refs")))
        .and(query_param("service", "git-receive-pack"))
        .respond_with(
            ResponseTemplate::new(200)
                .append_header("content-type", "application/x-git-receive-pack-advertisement")
                .set_body_bytes(advertisement(
                    "git-receive-pack",
                    &[("refs/heads/main", remote_sha)],
                )),
        )
        .mount(&gate.upstream)
        .await;
    Mock::given(method("POST"))
        .and(path(format!("/{OWNER}/{repo}.git/git-receive-pack")))
        .respond_with(
            ResponseTemplate::new(200)
                .append_header("content-type", "application/x-git-receive-pack-result")
                .set_body_bytes(report_status_ok("refs/heads/main")),
        )
        .mount(&gate.upstream)
        .await;
}

async fn mount_upload_advertisement(gate: &Gate, repo: &str) {
    // Reads never push objects: the advertised sha is decorative (ls-remote
    // only displays it), so a fixed dummy tip is fine here.
    const DISPLAY_SHA: &str = "1111111111111111111111111111111111111111";
    Mock::given(method("GET"))
        .and(path(format!("/{OWNER}/{repo}.git/info/refs")))
        .and(query_param("service", "git-upload-pack"))
        .respond_with(
            ResponseTemplate::new(200)
                .append_header("content-type", "application/x-git-upload-pack-advertisement")
                .set_body_bytes(advertisement(
                    "git-upload-pack",
                    &[("refs/heads/main", DISPLAY_SHA)],
                )),
        )
        .mount(&gate.upstream)
        .await;
}

async fn spawn_gate() -> Gate {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "gate-scoping-{}-{nanos}",
        std::process::id()
    ));
    std::fs::create_dir_all(&dir).unwrap();

    let upstream = MockServer::start().await;
    // The machine account is an active member of the owning org, so both
    // repos are own-sphere and policy alone would forward every push — the
    // scoping layer is what must stop the ungranted one.
    Mock::given(method("GET"))
        .and(path(format!("/user/memberships/orgs/{OWNER}")))
        .respond_with(
            ResponseTemplate::new(200).set_body_string(r#"{"state":"active"}"#),
        )
        .mount(&upstream)
        .await;

    let db = DbState::open(":memory:").unwrap();
    let audit_path = dir.join("audit.jsonl");
    let audit = Arc::new(Audit::open(&audit_path));
    let (scoped_token, free_token) = {
        let store = TokenStore::new(&db, &audit);
        let scoped = store.mint(SCOPED).unwrap();
        let free = store.mint(FREE).unwrap();
        (scoped, free)
    };
    db.agent_grant_upsert(SCOPED, &format!("{OWNER}/{GRANTED}")).unwrap();
    let state = Arc::new(Mutex::new(db));

    let token_getter: Arc<dyn Fn() -> Option<String> + Send + Sync> =
        Arc::new(|| Some(MACHINE_TOKEN.to_string()));
    let base = reqwest::Url::parse(&upstream.uri()).unwrap();
    let platform = Arc::new(GitHubPlatform::with_bases(
        base.clone(),
        base,
        token_getter.clone(),
    ));
    let policy = PolicyEngine::new(&PolicyFile::parse(POLICY).unwrap());
    let backend = Arc::new(StubBackend::new(state.clone(), audit.clone(), ApprovalOutcome::Approved).unwrap());
    let git = GitDeps::new(
        state.clone(),
        platform,
        policy,
        backend,
        MACHINE_LOGIN.to_string(),
        token_getter,
        APPROVAL_TIMEOUT,
    )
    .unwrap();

    let gate_state = GateState::with_git(state, audit, git);
    // Fully set-up gate: machine credential live, forwarding on.
    gate_state.set_forwarding(true);
    let app = router(gate_state);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        axum::serve(
            listener,
            app.into_make_service_with_connect_info::<SocketAddr>(),
        )
        .await
        .unwrap();
    });

    Gate {
        port,
        scoped_token,
        free_token,
        upstream,
        audit_path,
        dir,
    }
}

/// Run git with the gate-friendly env: no prompts, no system/global config,
/// protocol v0 so the canned v0 upstream advertisements apply.
fn run_git(dir: &Path, args: &[&str]) -> (bool, String) {
    let output = Command::new("git")
        .args(["-c", "protocol.version=0", "-c", "init.defaultBranch=main"])
        .args(args)
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .current_dir(dir)
        .output()
        .expect("git runs");
    let text = format!(
        "{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    (output.status.success(), text)
}

/// Fresh repo with one commit on `main`.
fn init_repo(dir: &Path, name: &str) -> PathBuf {
    let repo = dir.join(name);
    std::fs::create_dir_all(&repo).unwrap();
    let (ok, out) = run_git(&repo, &["init", "-b", "main"]);
    assert!(ok, "init: {out}");
    let (ok, out) = run_git(&repo, &["config", "user.email", "gate@example.invalid"]);
    assert!(ok, "config: {out}");
    let (ok, out) = run_git(&repo, &["config", "user.name", "Gate Test"]);
    assert!(ok, "config: {out}");
    std::fs::write(repo.join("file.txt"), "hello\n").unwrap();
    let (ok, out) = run_git(&repo, &["add", "."]);
    assert!(ok, "add: {out}");
    let (ok, out) = run_git(&repo, &["commit", "-m", "seed commit"]);
    assert!(ok, "commit: {out}");
    repo
}

/// Local repo whose `main` is one commit AHEAD of `remote_sha`: a genuine
/// fast-forward push pair. The advertised remote tip is the parent, so the
/// client has something to POST.
fn ff_repo(dir: &Path, name: &str) -> (PathBuf, String) {
    let repo = init_repo(dir, name);
    std::fs::write(repo.join("file.txt"), "hello\nworld\n").unwrap();
    let (ok, out) = run_git(&repo, &["add", "."]);
    assert!(ok, "add: {out}");
    let (ok, out) = run_git(&repo, &["commit", "-m", "second commit"]);
    assert!(ok, "commit: {out}");
    let (ok, out) = run_git(&repo, &["rev-parse", "main~1"]);
    assert!(ok, "rev-parse: {out}");
    (repo, out.trim().to_string())
}

async fn receive_pack_hits(gate: &Gate, repo: &str) -> Vec<wiremock::Request> {
    gate.upstream_requests()
        .await
        .into_iter()
        .filter(|r| {
            r.method == wiremock::http::Method::POST
                && r.url.path() == &format!("/{OWNER}/{repo}.git/git-receive-pack")
        })
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoped_agent_pushes_granted_repo_forwards() {
    let gate = spawn_gate().await;
    let (repo, remote_sha) = ff_repo(&gate.dir, "granted-push");
    mount_receive_repo(&gate, GRANTED, &remote_sha).await;
    let (ok, out) = run_git(
        &repo,
        &[
            "push",
            &gate.credentialed_url(&gate.scoped_token, GRANTED),
            "main",
        ],
    );
    assert!(ok, "granted push must forward: {out}");
    assert!(
        !receive_pack_hits(&gate, GRANTED).await.is_empty(),
        "upstream receive-pack was called"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoped_agent_push_outside_scope_denied_before_upstream() {
    let gate = spawn_gate().await;
    let (repo, remote_sha) = ff_repo(&gate.dir, "ungranted-push");
    mount_receive_repo(&gate, OTHER, &remote_sha).await;
    let (ok, out) = run_git(
        &repo,
        &[
            "push",
            &gate.credentialed_url(&gate.scoped_token, OTHER),
            "main",
        ],
    );
    assert!(!ok, "ungranted push must fail at the gate: {out}");
    assert!(
        receive_pack_hits(&gate, OTHER).await.is_empty(),
        "nothing may reach the upstream receive-pack endpoint"
    );
    let denies: Vec<_> = gate
        .push_audit()
        .into_iter()
        .filter(|l| l["decision"] == "deny")
        .collect();
    assert!(
        denies
            .iter()
            .any(|l| l["basis"].as_str().unwrap_or("").contains("scoping")),
        "deny audited under a scoping basis; push audit: {:?}",
        gate.push_audit()
    );
    assert_eq!(
        denies.len(),
        1,
        "exactly one deny entry for the whole attempt: {denies:?}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unscoped_agent_keeps_machine_wide_push() {
    let gate = spawn_gate().await;
    let (repo, remote_sha) = ff_repo(&gate.dir, "free-push");
    mount_receive_repo(&gate, OTHER, &remote_sha).await;
    let (ok, out) = run_git(
        &repo,
        &[
            "push",
            &gate.credentialed_url(&gate.free_token, OTHER),
            "main",
        ],
    );
    assert!(ok, "unscoped agent behavior is unchanged: {out}");
    assert!(
        !receive_pack_hits(&gate, OTHER).await.is_empty(),
        "unscoped push forwards as before"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scoping_never_touches_reads() {
    let gate = spawn_gate().await;
    mount_upload_advertisement(&gate, OTHER).await;
    let dir = gate.dir.join("read-check");
    std::fs::create_dir_all(&dir).unwrap();
    let (ok, out) = run_git(
        &dir,
        &[
            "ls-remote",
            &gate.credentialed_url(&gate.scoped_token, OTHER),
        ],
    );
    assert!(ok, "reads pass through regardless of scope (GATE-002): {out}");
    assert!(out.contains("refs/heads/main"), "advertisement visible: {out}");
}
