//! iOS owns scheduling and WSS; the shared Rust core owns WireGuard, TCP and TLS.
use hey_tunnel::Tunnel;
use std::{
    ffi::{CStr, CString, c_char},
    slice,
};

pub struct Client {
    tunnel: Tunnel,
    error: CString,
}
#[derive(serde::Deserialize)]
struct Config {
    private_key: String,
    router_public_key: String,
    tunnel_address: String,
    backend_host: String,
    dns_server: Option<String>,
    tls: bool,
    server_name: String,
    ca_certificate: Option<String>,
}
impl Client {
    fn result<T>(&mut self, result: Result<T, String>, ok: impl FnOnce(T) -> i32) -> i32 {
        match result {
            Ok(value) => ok(value),
            Err(error) => {
                self.error = CString::new(error.replace('\0', "")).unwrap();
                -1
            }
        }
    }
}
// Pointers are borrowed only for the duration of each call. Swift serializes all
// access on its transport actor and frees the handle after cancelling its tasks.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_create(config: *const c_char) -> *mut Client {
    let result = (|| {
        let config: Config = serde_json::from_slice(unsafe { CStr::from_ptr(config) }.to_bytes())
            .map_err(|e| e.to_string())?;
        let mut tunnel = Tunnel::new(
            &config.private_key,
            &config.router_public_key,
            &config.tunnel_address,
            &config.backend_host,
            config.dns_server,
        )?;
        if config.tls {
            tunnel.configure_tls(
                &config.server_name,
                config.ca_certificate.as_deref().unwrap_or(""),
            )?;
        }
        Ok::<_, String>(Client {
            tunnel,
            error: CString::default(),
        })
    })();
    result
        .map(|client| Box::into_raw(Box::new(client)))
        .unwrap_or(std::ptr::null_mut())
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_destroy(client: *mut Client) {
    if !client.is_null() {
        drop(unsafe { Box::from_raw(client) });
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_error(client: *mut Client) -> *const c_char {
    unsafe { &*client }.error.as_ptr()
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_ready(client: *mut Client) -> bool {
    unsafe { &*client }.tunnel.ready()
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_poll(client: *mut Client) -> i32 {
    let c = unsafe { &mut *client };
    let r = c.tunnel.poll();
    c.result(r, |_| 0)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_next_delay(client: *mut Client) -> u32 {
    unsafe { &mut *client }.tunnel.next_delay()
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_receive(client: *mut Client, bytes: *const u8, len: usize) -> i32 {
    let c = unsafe { &mut *client };
    let r = c
        .tunnel
        .receive(unsafe { slice::from_raw_parts(bytes, len) });
    c.result(r, |_| 0)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_packet(client: *mut Client, bytes: *mut u8) -> i32 {
    let c = unsafe { &mut *client };
    match c.tunnel.take_packet() {
        None => 0,
        Some(packet) => {
            // All FFI receive buffers have capacity 65536; WireGuard MTU is 1280.
            if packet.len() > 65536 {
                return -1;
            }
            unsafe {
                std::ptr::copy_nonoverlapping(packet.as_ptr(), bytes, packet.len());
            }
            packet.len() as i32
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_open(client: *mut Client, port: u16) -> i32 {
    let c = unsafe { &mut *client };
    let r = c.tunnel.open(port);
    c.result(r, |id| id as i32)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_write(
    client: *mut Client,
    id: u32,
    bytes: *const u8,
    len: usize,
) -> i32 {
    let c = unsafe { &mut *client };
    let r = c
        .tunnel
        .write(id, unsafe { slice::from_raw_parts(bytes, len) });
    c.result(r, |n| n as i32)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_read(client: *mut Client, id: u32, bytes: *mut u8) -> i32 {
    let c = unsafe { &mut *client };
    let r = c.tunnel.read(id).and_then(|data| {
        if data.len() <= 65536 {
            Ok(data)
        } else {
            Err("Response buffer exceeded".into())
        }
    });
    c.result(r, |data| {
        unsafe {
            std::ptr::copy_nonoverlapping(data.as_ptr(), bytes, data.len());
        }
        data.len() as i32
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_finished(client: *mut Client, id: u32) -> i32 {
    let c = unsafe { &mut *client };
    let r = c.tunnel.finished(id);
    c.result(r, i32::from)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_close(client: *mut Client, id: u32) {
    unsafe { &mut *client }.tunnel.close(id);
}
