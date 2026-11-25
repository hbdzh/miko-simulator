//! Authenticated loopback ADB relay for avo-vmm's hybrid vsock.
//! The handshake follows Avo's Apache-2.0 ADBAuthGate.swift.

use std::io;
use std::net::{Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use base64::Engine;
use core_foundation::base::TCFType;
use core_foundation::{data::CFData, dictionary::CFDictionary, string::CFString};
use security_framework::key::{Algorithm, SecKey};
use security_framework_sys::item::{
    kSecAttrKeyClass, kSecAttrKeyClassPublic, kSecAttrKeyType, kSecAttrKeyTypeRSA,
};
use security_framework_sys::key::SecKeyCreateWithData;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UnixStream};
use tokio::task::{JoinHandle, JoinSet};
use tokio::time::timeout;

const CNXN: u32 = u32::from_le_bytes(*b"CNXN");
const AUTH: u32 = u32::from_le_bytes(*b"AUTH");
const ADB_PORT: u32 = 6520;

pub struct AdbForwarder {
    address: SocketAddr,
    task: JoinHandle<()>,
}

impl AdbForwarder {
    pub async fn start(vsock: PathBuf, public_key: &str) -> io::Result<Self> {
        let key = Arc::new(decode_key(public_key)?);
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let address = listener.local_addr()?;
        let task = tokio::spawn(async move {
            let mut clients = JoinSet::new();
            loop {
                tokio::select! {
                    accepted = listener.accept(), if clients.len() < 16 => {
                        let Ok((socket, _)) = accepted else { break };
                        let (key, path) = (key.clone(), vsock.clone());
                        clients.spawn(async move { let _ = forward(socket, &path, &key).await; });
                    }
                    _ = clients.join_next(), if !clients.is_empty() => {}
                }
            }
        });
        Ok(Self { address, task })
    }

    pub fn address(&self) -> SocketAddr {
        self.address
    }
}

impl Drop for AdbForwarder {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn forward(mut client: TcpStream, path: &Path, key: &SecKey) -> io::Result<()> {
    let mut guest = timeout(Duration::from_secs(10), async {
        let connect = admit(&mut client, key).await?;
        let mut guest = connect_vsock(path, ADB_PORT).await?;
        guest.write_all(&connect).await?;
        Ok::<_, io::Error>(guest)
    })
    .await??;
    tokio::io::copy_bidirectional(&mut client, &mut guest).await?;
    Ok(())
}

/// Connect to an Android guest port through the Avo hybrid vsock socket.
pub async fn connect_vsock(path: &Path, port: u32) -> io::Result<UnixStream> {
    let mut guest = UnixStream::connect(path).await?;
    guest
        .write_all(format!("CONNECT {port}\n").as_bytes())
        .await?;
    // Consume just the handshake, leaving the guest protocol's bytes untouched.
    let mut reply = Vec::new();
    while reply.len() < 32 {
        let byte = guest.read_u8().await?;
        if byte == b'\n' {
            if reply.starts_with(b"OK ") {
                return Ok(guest);
            }
            break;
        }
        reply.push(byte);
    }
    Err(io::Error::other(format!("Avo vsock refused port {port}")))
}

async fn admit(client: &mut TcpStream, key: &SecKey) -> io::Result<Vec<u8>> {
    let (command, _, mut connect) = packet(client).await?;
    if command != CNXN {
        return Err(io::Error::other("expected ADB CNXN"));
    }
    for _ in 0..16 {
        let mut token = [0; 20];
        getrandom::fill(&mut token).map_err(|error| io::Error::other(error.to_string()))?;
        let checksum = token.iter().map(|byte| u32::from(*byte)).sum();
        let mut challenge = Vec::with_capacity(44);
        for word in [AUTH, 1, 0, 20, checksum, !AUTH] {
            challenge.extend_from_slice(&word.to_le_bytes());
        }
        challenge.extend_from_slice(&token);
        client.write_all(&challenge).await?;
        let (command, kind, signature) = packet(client).await?;
        if command != AUTH || kind != 2 {
            break;
        }
        if key
            .verify_signature(
                Algorithm::RSASignatureDigestPKCS1v15SHA1,
                &token,
                &signature[24..],
            )
            .is_ok_and(|valid| valid)
        {
            let checksum: u32 = connect[24..].iter().map(|byte| u32::from(*byte)).sum();
            connect[16..20].copy_from_slice(&checksum.to_le_bytes());
            return Ok(connect);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::PermissionDenied,
        "untrusted ADB key",
    ))
}

async fn packet(client: &mut TcpStream) -> io::Result<(u32, u32, Vec<u8>)> {
    let mut header = [0; 24];
    client.read_exact(&mut header).await?;
    let [command, arg, _, length, _, magic] = header.as_chunks::<4>().0 else {
        return Err(io::Error::other("invalid ADB header"));
    };
    let command = u32::from_le_bytes(*command);
    let length = u32::from_le_bytes(*length) as usize;
    if command != !u32::from_le_bytes(*magic) || length > 64 * 1024 {
        return Err(io::Error::other("invalid ADB handshake packet"));
    }
    let mut bytes = Vec::from(header);
    bytes.resize(24 + length, 0);
    client.read_exact(&mut bytes[24..]).await?;
    Ok((command, u32::from_le_bytes(*arg), bytes))
}

#[allow(unsafe_code)]
fn decode_key(text: &str) -> io::Result<SecKey> {
    let encoded = text.split_whitespace().next().unwrap_or_default();
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .map_err(io::Error::other)?;
    if bytes.len() != 524 || bytes[..4] != 64u32.to_le_bytes() {
        return Err(io::Error::other("invalid adbkey.pub"));
    }
    // Android stores a 2048-bit modulus and exponent in little-endian order.
    // A PKCS#1 public key is a DER sequence containing those two integers.
    let mut modulus = bytes[8..264].to_vec();
    modulus.reverse();
    let exponent = [bytes[523], bytes[522], bytes[521], bytes[520]];
    let first = exponent
        .iter()
        .position(|&byte| byte != 0)
        .ok_or_else(|| io::Error::other("invalid ADB RSA exponent"))?;
    let exponent = &exponent[first..];
    let modulus_pad = usize::from(modulus[0] & 0x80 != 0);
    let exponent_pad = usize::from(exponent[0] & 0x80 != 0);
    let length = (4 + modulus.len() + modulus_pad + 2 + exponent.len() + exponent_pad) as u16;
    let mut der = vec![0x30, 0x82];
    der.extend_from_slice(&length.to_be_bytes());
    der.extend_from_slice(&[0x02, 0x82, 0x01, modulus_pad as u8]);
    if modulus_pad != 0 {
        der.push(0);
    }
    der.extend(modulus);
    der.extend_from_slice(&[0x02, (exponent.len() + exponent_pad) as u8]);
    if exponent_pad != 0 {
        der.push(0);
    }
    der.extend_from_slice(exponent);
    let data = CFData::from_buffer(&der);
    // SAFETY: the attributes are Security.framework constants, the CFData and
    // dictionary live through the call, and a nonnull return is owned by us.
    unsafe {
        let attributes = CFDictionary::from_CFType_pairs(&[
            (
                CFString::wrap_under_get_rule(kSecAttrKeyType),
                CFString::wrap_under_get_rule(kSecAttrKeyTypeRSA),
            ),
            (
                CFString::wrap_under_get_rule(kSecAttrKeyClass),
                CFString::wrap_under_get_rule(kSecAttrKeyClassPublic),
            ),
        ]);
        let key = SecKeyCreateWithData(
            data.as_concrete_TypeRef(),
            attributes.as_concrete_TypeRef(),
            std::ptr::null_mut(),
        );
        if key.is_null() {
            return Err(io::Error::other("cannot import adbkey.pub"));
        }
        Ok(SecKey::wrap_under_create_rule(key))
    }
}
