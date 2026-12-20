use super::*;
use std::{
    ffi::{CStr, CString, c_char},
    sync::LazyLock,
};
use tokio::runtime::{Builder, Runtime};

static SERVER: Mutex<Option<(Runtime, tokio::task::JoinHandle<()>)>> = Mutex::new(None);
static EVENTS: LazyLock<Events> = LazyLock::new(Events::default);
const ADDRESS: &str = "127.0.0.1:18443";

fn output(value: Value) -> *mut c_char {
    CString::new(value.to_string()).unwrap().into_raw()
}

fn start(host: &str, ip: &str, token: &str, raw: bool) -> std::result::Result<Value, &'static str> {
    let mut server = SERVER.lock().unwrap();
    if server.is_some() {
        return Err("already_running");
    }
    let target = Target::new(host, ip, token, EVENTS.clone()).map_err(|_| "invalid_target")?;
    let (tls, public) = identity(raw).map_err(|_| "identity")?;
    let runtime = Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|_| "runtime")?;
    let listener = runtime
        .block_on(TcpListener::bind(ADDRESS))
        .map_err(|_| "bind")?;
    let task = runtime.spawn(serve(listener, tls, Arc::new(target)));
    *server = Some((runtime, task));
    log(
        &EVENTS,
        0,
        "listener",
        if raw { "rpk" } else { "x509" },
        0,
        0,
    );
    Ok(json!({"identity":public}))
}

// The Swift caller keeps the three NUL-terminated strings alive only for this call.
#[unsafe(no_mangle)]
unsafe extern "C" fn rl_start(
    host: *const c_char,
    ip: *const c_char,
    token: *const c_char,
    raw: bool,
) -> *mut c_char {
    let [host, ip, token] =
        [host, ip, token].map(|p| unsafe { CStr::from_ptr(p) }.to_str().unwrap_or_default());
    output(start(host, ip, token, raw).unwrap_or_else(|code| json!({"error":code})))
}

#[unsafe(no_mangle)]
extern "C" fn rl_stop() {
    if let Some((runtime, _)) = SERVER.lock().unwrap().take() {
        drop(runtime);
        log(&EVENTS, 0, "listener", "stopped", 0, 0);
    }
}

#[unsafe(no_mangle)]
extern "C" fn rl_running() -> bool {
    SERVER
        .lock()
        .unwrap()
        .as_ref()
        .is_some_and(|(_, task)| !task.is_finished())
}

#[unsafe(no_mangle)]
extern "C" fn rl_events() -> *mut c_char {
    output(json!(*EVENTS.lock().unwrap()))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn rl_free(p: *mut c_char) {
    drop(unsafe { CString::from_raw(p) });
}
