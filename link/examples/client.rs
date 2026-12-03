use std::ffi::{CStr, CString};
fn main() {
    let id = CString::new(std::env::args().nth(1).unwrap()).unwrap();
    let mut buf = [0i8; 256];
    let t = std::time::Instant::now();
    let port = magilink::ml_client_open(id.as_ptr(), buf.as_mut_ptr(), 256);
    println!("client port {port} in {:?} {}", t.elapsed(), unsafe { CStr::from_ptr(buf.as_ptr()) }.to_string_lossy());
    let mut rtt = 0u32;
    for _ in 0..8 { let p = magilink::ml_client_path(id.as_ptr(), &mut rtt); println!("path {p} rtt {rtt}"); std::thread::sleep(std::time::Duration::from_secs(2)); }
}
