//! Length-prefixed Protobuf framing for the peer-federation wire protocol.
//!
//! Each frame on the wire is a little-endian u32 byte length followed by a
//! Protobuf-encoded `Envelope`. Frames larger than `MAX_FRAME_BYTES` are rejected.

use std::io;

use peer_proto::v1::Envelope;
use peer_proto::MAX_FRAME_BYTES;
use prost::Message;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// Reads envelopes off a stream. Dropping a pending [`FrameReader::next`]
/// loses nothing: a partial frame stays here for the next call.
#[derive(Default)]
pub struct FrameReader {
    unread: Vec<u8>,
}

impl FrameReader {
    pub fn with_unread(unread: Vec<u8>) -> Self {
        Self { unread }
    }

    /// Bytes taken off the stream that no returned envelope covers.
    pub fn unread(&self) -> &[u8] {
        &self.unread
    }

    pub async fn next<R: AsyncRead + Unpin>(&mut self, reader: &mut R) -> io::Result<Envelope> {
        loop {
            let missing = match self.unread.first_chunk::<4>() {
                None => 4 - self.unread.len(),
                Some(len_buf) => {
                    let len = u32::from_le_bytes(*len_buf);
                    if len > MAX_FRAME_BYTES {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            format!("frame length {len} exceeds {MAX_FRAME_BYTES}"),
                        ));
                    }
                    let end = 4 + len as usize;
                    if self.unread.len() >= end {
                        let env = decode_envelope(&self.unread[4..end]);
                        self.unread.drain(..end);
                        return env;
                    }
                    end - self.unread.len()
                }
            };
            // Never past the frame: what is still in the socket needs no
            // carrying across a daemon replacement.
            self.unread.reserve(missing);
            if (&mut *reader)
                .take(missing as u64)
                .read_buf(&mut self.unread)
                .await?
                == 0
            {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
        }
    }
}

fn decode_envelope(bytes: &[u8]) -> io::Result<Envelope> {
    #[cfg(all(test, feature = "path-bench"))]
    let received = super::path_bench::tick();
    let env = Envelope::decode(bytes)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("decode: {e}")))?;
    #[cfg(all(test, feature = "path-bench"))]
    if matches!(
        env.payload,
        Some(peer_proto::v1::envelope::Payload::Input(_))
    ) {
        super::path_bench::KEY_START.store(received, std::sync::atomic::Ordering::Relaxed);
    }
    Ok(env)
}

/// One envelope from a stream that is read by nothing else.
#[cfg(test)]
pub async fn read_envelope<R: AsyncRead + Unpin>(reader: &mut R) -> io::Result<Envelope> {
    FrameReader::default().next(reader).await
}

pub async fn write_envelope<W: AsyncWrite + Unpin>(
    writer: &mut W,
    envelope: &Envelope,
) -> io::Result<()> {
    let bytes = envelope.encode_to_vec();
    let len = bytes.len();
    if len > MAX_FRAME_BYTES as usize {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("frame length {len} exceeds {MAX_FRAME_BYTES}"),
        ));
    }
    writer.write_all(&(len as u32).to_le_bytes()).await?;
    writer.write_all(&bytes).await?;
    writer.flush().await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use peer_proto::v1::{envelope, Pong};
    use tokio::io::duplex;

    #[tokio::test]
    async fn roundtrip_via_duplex() {
        let (mut a, mut b) = duplex(4096);

        let env = Envelope {
            seq: 9,
            correlation_id: 0,
            payload: Some(envelope::Payload::Pong(Pong { nonce: 42 })),
        };
        write_envelope(&mut a, &env).await.unwrap();
        drop(a);

        let got = read_envelope(&mut b).await.unwrap();
        assert_eq!(got.seq, 9);
        match got.payload.unwrap() {
            envelope::Payload::Pong(p) => assert_eq!(p.nonce, 42),
            _ => panic!("wrong variant"),
        }
    }

    #[tokio::test]
    async fn rejects_oversized_frame() {
        let (mut a, mut b) = duplex(64);
        // Write a bogus length larger than MAX_FRAME_BYTES.
        let bad = (MAX_FRAME_BYTES + 1).to_le_bytes();
        tokio::io::AsyncWriteExt::write_all(&mut a, &bad)
            .await
            .unwrap();
        let err = read_envelope(&mut b).await.unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }

    /// P3 capability plumbing, wire boundary: a `Hello.capabilities` entry
    /// with invalid UTF-8 bytes must make `read_envelope` return a clean
    /// `InvalidData` error, not panic -- this is the function every caller
    /// (`connection::reader_loop`, the CLI client) actually calls, so this
    /// is the layer where the safety guarantee has to hold in practice.
    /// `peer_proto`'s own `capabilities_invalid_utf8_bytes_fail_decode_gracefully`
    /// covers the same corruption at the raw `Envelope::decode` level;
    /// this confirms it survives the length-prefix framing on top of that.
    #[tokio::test]
    async fn rejects_invalid_utf8_capability_bytes() {
        use peer_proto::v1::{envelope, Hello};

        let placeholder = "xxxxxxxx";
        let env = Envelope {
            seq: 1,
            correlation_id: 0,
            payload: Some(envelope::Payload::Hello(Hello {
                protocol_version: "1.0.0".into(),
                peer_id: vec![0xAB; 16],
                display_name: "corrupt-frame-test".into(),
                capabilities: vec![placeholder.to_string()],
                app_version: "test".into(),
                cli_bin_dirs: vec![],
                session_host_socket: String::new(),
                project_owner_aliases: vec![],
                host_instance_id: vec![],
            })),
        };
        let mut encoded = env.encode_to_vec();
        let marker = placeholder.as_bytes();
        let pos = encoded
            .windows(marker.len())
            .position(|w| w == marker)
            .expect("placeholder capability bytes not found in encoded message");
        for b in &mut encoded[pos..pos + marker.len()] {
            *b = 0x80; // never valid UTF-8 on its own
        }

        let (mut a, mut b) = duplex(4096);
        tokio::io::AsyncWriteExt::write_all(&mut a, &(encoded.len() as u32).to_le_bytes())
            .await
            .unwrap();
        tokio::io::AsyncWriteExt::write_all(&mut a, &encoded)
            .await
            .unwrap();

        let err = read_envelope(&mut b).await.unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }
}
