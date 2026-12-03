use std::ffi::{CString, CStr};
fn main() {
    let mut key = [0u8; 32];
    magilink::ml_generate_key(key.as_mut_ptr());
    let mut buf = [0i8; 256];
    let r = magilink::ml_host_start(key.as_ptr(), 7788, buf.as_mut_ptr(), 256);
    let id = unsafe { CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().to_string();
    println!("host {r} id {id}");
    for _ in 0..50 { if magilink::ml_host_online() == 1 { break; } std::thread::sleep(std::time::Duration::from_millis(200)); }
    println!("online {}", magilink::ml_host_online());
    let cid = CString::new(id.clone()).unwrap();
    let t = std::time::Instant::now();
    let port = magilink::ml_client_open(cid.as_ptr(), buf.as_mut_ptr(), 256);
    println!("client port {port} in {:?} err {}", t.elapsed(), if port < 0 { unsafe { CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().to_string() } else { String::new() });
    let mut rtt = 0u32;
    println!("path {} rtt {rtt}", magilink::ml_client_path(cid.as_ptr(), &mut rtt));
    for _ in 0..10 { std::thread::sleep(std::time::Duration::from_secs(2)); let p = magilink::ml_client_path(cid.as_ptr(), &mut rtt); println!("path {p} rtt {rtt}"); }
}
