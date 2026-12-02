use base::message_proto::{
    cliprdr, message, Cliprdr, CliprdrFileContentsRequest, CliprdrServerFormatDataRequest,
    CliprdrServerFormatListResponse, Message,
};
use hbb_common::{allow_err, log, Stream};
use serde::Serialize;
use std::{
    collections::VecDeque,
    fs::{self, File},
    io::Write,
    path::{Component, Path, PathBuf},
};

const FILE_DESCRIPTOR_W_SIZE: usize = 592;
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
const CB_RESPONSE_OK: i32 = 1;
const FILECONTENTS_RANGE: i32 = 2;
const CHUNK_SIZE: u64 = 64 * 1024;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct RemoteClipFile {
    pub index: i32,
    pub name: String,
    pub size: u64,
    pub is_dir: bool,
}

pub fn parse_file_group_descriptor_w(data: &[u8]) -> Vec<RemoteClipFile> {
    if data.len() < 4 {
        return Vec::new();
    }
    let count = u32::from_le_bytes([data[0], data[1], data[2], data[3]]) as usize;
    let max_items = (data.len() - 4) / FILE_DESCRIPTOR_W_SIZE;
    let count = count.min(max_items);
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let base = 4 + i * FILE_DESCRIPTOR_W_SIZE;
        let attrs = u32::from_le_bytes([
            data[base + 36],
            data[base + 37],
            data[base + 38],
            data[base + 39],
        ]);
        let size_high = u32::from_le_bytes([
            data[base + 64],
            data[base + 65],
            data[base + 66],
            data[base + 67],
        ]) as u64;
        let size_low = u32::from_le_bytes([
            data[base + 68],
            data[base + 69],
            data[base + 70],
            data[base + 71],
        ]) as u64;
        let name_bytes = &data[base + 72..base + FILE_DESCRIPTOR_W_SIZE];
        let mut utf16 = Vec::with_capacity(260);
        for pair in name_bytes.chunks_exact(2) {
            let unit = u16::from_le_bytes([pair[0], pair[1]]);
            if unit == 0 {
                break;
            }
            utf16.push(unit);
        }
        let name = String::from_utf16_lossy(&utf16).trim().to_owned();
        if name.is_empty() {
            continue;
        }
        out.push(RemoteClipFile {
            index: i as i32,
            name,
            size: (size_high << 32) | size_low,
            is_dir: (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0,
        });
    }
    out
}

fn sanitize_relative_path(raw: &str) -> Option<PathBuf> {
    let normalized = raw.replace('\\', "/");
    let mut clean = PathBuf::new();
    for comp in Path::new(&normalized).components() {
        if let Component::Normal(part) = comp {
            clean.push(part);
        }
    }
    if clean.as_os_str().is_empty() {
        None
    } else {
        Some(clean)
    }
}

#[cfg(target_os = "android")]
struct ActiveDownload {
    save_dir: PathBuf,
    queue: VecDeque<RemoteClipFile>,
    current: Option<(RemoteClipFile, File, u64)>,
    current_stream_id: i32,
    total_bytes: u64,
    done_bytes: u64,
    saved_count: usize,
    first_saved_path: String,
    last_reported_pct: i32,
}

#[cfg(target_os = "android")]
#[derive(Default)]
pub struct AndroidClipFileReceiver {
    files: Vec<RemoteClipFile>,
    next_stream_id: i32,
    active: Option<ActiveDownload>,
}

#[cfg(target_os = "android")]
impl AndroidClipFileReceiver {
    pub async fn handle_cliprdr(
        &mut self,
        clip: Cliprdr,
        peer: &mut Stream,
        emit: impl Fn(&str, &str),
    ) {
        match clip.union {
            Some(cliprdr::Union::FormatList(fl)) => {
                let fgd_id = fl
                    .formats
                    .iter()
                    .find(|f| f.format.eq_ignore_ascii_case("FileGroupDescriptorW"))
                    .map(|f| f.id);
                let resp = Message {
                    union: Some(message::Union::Cliprdr(Cliprdr {
                        union: Some(cliprdr::Union::FormatListResponse(
                            CliprdrServerFormatListResponse {
                                msg_flags: CB_RESPONSE_OK,
                                ..Default::default()
                            },
                        )),
                        ..Default::default()
                    })),
                    ..Default::default()
                };
                allow_err!(peer.send(&resp).await);
                if let Some(requested_format_id) = fgd_id {
                    let req = Message {
                        union: Some(message::Union::Cliprdr(Cliprdr {
                            union: Some(cliprdr::Union::FormatDataRequest(
                                CliprdrServerFormatDataRequest {
                                    requested_format_id,
                                    ..Default::default()
                                },
                            )),
                            ..Default::default()
                        })),
                        ..Default::default()
                    };
                    allow_err!(peer.send(&req).await);
                }
            }
            Some(cliprdr::Union::FormatDataResponse(fdr)) => {
                if fdr.msg_flags != CB_RESPONSE_OK {
                    return;
                }
                let parsed = parse_file_group_descriptor_w(&fdr.format_data);
                if parsed.is_empty() {
                    return;
                }
                let total_size: u64 = parsed.iter().filter(|f| !f.is_dir).map(|f| f.size).sum();
                let payload = serde_json::json!({
                    "files": parsed,
                    "total_size": total_size,
                    "count": parsed.iter().filter(|f| !f.is_dir).count(),
                })
                .to_string();
                self.files = parsed;
                emit("remote_clip_files", &payload);
            }
            Some(cliprdr::Union::FileContentsResponse(fcr)) => {
                self.handle_contents_response(fcr, peer, &emit).await;
            }
            _ => {}
        }
    }

    pub async fn start_save(
        &mut self,
        save_dir: String,
        peer: &mut Stream,
        emit: impl Fn(&str, &str),
    ) {
        if self.files.is_empty() {
            return;
        }
        let save_dir_path = PathBuf::from(save_dir);
        if let Err(err) = fs::create_dir_all(&save_dir_path) {
            log::error!("Failed to create clipboard save dir {:?}: {}", save_dir_path, err);
            let payload = serde_json::json!({
                "status": "error",
                "error": format!("无法创建保存目录: {err}"),
            })
            .to_string();
            emit("remote_clip_file_progress", &payload);
            return;
        }

        let mut queue = VecDeque::new();
        let mut total_bytes = 0u64;
        for f in &self.files {
            if f.is_dir {
                if let Some(rel) = sanitize_relative_path(&f.name) {
                    let _ = fs::create_dir_all(save_dir_path.join(rel));
                }
            } else {
                total_bytes = total_bytes.saturating_add(f.size);
                queue.push_back(f.clone());
            }
        }
        if queue.is_empty() {
            let payload = serde_json::json!({
                "status": "done",
                "count": self.files.len(),
                "path": save_dir_path.to_string_lossy(),
            })
            .to_string();
            emit("remote_clip_file_progress", &payload);
            return;
        }

        self.active = Some(ActiveDownload {
            save_dir: save_dir_path,
            queue,
            current: None,
            current_stream_id: 0,
            total_bytes,
            done_bytes: 0,
            saved_count: 0,
            first_saved_path: String::new(),
            last_reported_pct: -1,
        });
        self.advance_download(peer, &emit).await;
    }

    async fn handle_contents_response(
        &mut self,
        fcr: base::message_proto::CliprdrFileContentsResponse,
        peer: &mut Stream,
        emit: &impl Fn(&str, &str),
    ) {
        let Some(active) = self.active.as_mut() else {
            return;
        };
        if fcr.stream_id != active.current_stream_id {
            return;
        }
        if fcr.msg_flags != CB_RESPONSE_OK {
            self.active = None;
            let payload = serde_json::json!({
                "status": "error",
                "error": "被控端读取文件失败",
            })
            .to_string();
            emit("remote_clip_file_progress", &payload);
            return;
        }
        let mut finished_current = false;
        let mut next_req: Option<(i32, i32, u64, u32)> = None;
        let mut progress_payload: Option<String> = None;

        if let Some((entry, file, offset)) = active.current.as_mut() {
            if !fcr.requested_data.is_empty() {
                if let Err(err) = file.write_all(&fcr.requested_data) {
                    self.active = None;
                    let payload = serde_json::json!({
                        "status": "error",
                        "error": format!("写入手机失败: {err}"),
                    })
                    .to_string();
                    emit("remote_clip_file_progress", &payload);
                    return;
                }
                let wrote = fcr.requested_data.len() as u64;
                *offset = offset.saturating_add(wrote);
                active.done_bytes = active.done_bytes.saturating_add(wrote);
            }
            let pct = if active.total_bytes > 0 {
                ((active.done_bytes * 100) / active.total_bytes).min(100) as i32
            } else {
                100
            };
            if pct != active.last_reported_pct {
                active.last_reported_pct = pct;
                progress_payload = Some(
                    serde_json::json!({
                        "status": "downloading",
                        "name": entry.name,
                        "pct": pct,
                        "done": active.done_bytes,
                        "total": active.total_bytes,
                    })
                    .to_string(),
                );
            }
            if *offset >= entry.size || fcr.requested_data.is_empty() {
                let _ = file.flush();
                finished_current = true;
            } else {
                let remaining = entry.size - *offset;
                let req_len = remaining.min(CHUNK_SIZE) as u32;
                self.next_stream_id = self.next_stream_id.wrapping_add(1).max(1);
                active.current_stream_id = self.next_stream_id;
                next_req = Some((active.current_stream_id, entry.index, *offset, req_len));
            }
        }

        if let Some(payload) = progress_payload {
            emit("remote_clip_file_progress", &payload);
        }

        if finished_current {
            if let Some(active) = self.active.as_mut() {
                active.current = None;
                active.saved_count += 1;
            }
            self.advance_download(peer, emit).await;
        } else if let Some((stream_id, list_index, offset, req_len)) = next_req {
            send_range_request(peer, stream_id, list_index, offset, req_len).await;
        }
    }

    async fn advance_download(&mut self, peer: &mut Stream, emit: &impl Fn(&str, &str)) {
        loop {
            let next_entry = {
                let Some(active) = self.active.as_mut() else {
                    return;
                };
                active.queue.pop_front()
            };
            let Some(entry) = next_entry else {
                if let Some(active) = self.active.take() {
                    let payload = serde_json::json!({
                        "status": "done",
                        "count": active.saved_count,
                        "path": if active.first_saved_path.is_empty() {
                            active.save_dir.to_string_lossy().into_owned()
                        } else {
                            active.first_saved_path
                        },
                    })
                    .to_string();
                    emit("remote_clip_file_progress", &payload);
                }
                return;
            };

            let Some(rel) = sanitize_relative_path(&entry.name) else {
                continue;
            };
            let target_path = {
                let Some(active) = self.active.as_ref() else {
                    return;
                };
                active.save_dir.join(rel)
            };
            if let Some(parent) = target_path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            let file = match File::create(&target_path) {
                Ok(f) => f,
                Err(err) => {
                    self.active = None;
                    let payload = serde_json::json!({
                        "status": "error",
                        "error": format!("创建文件失败: {err}"),
                    })
                    .to_string();
                    emit("remote_clip_file_progress", &payload);
                    return;
                }
            };
            if let Some(active) = self.active.as_mut() {
                if active.first_saved_path.is_empty() {
                    active.first_saved_path = target_path.to_string_lossy().into_owned();
                }
                if entry.size == 0 {
                    active.saved_count += 1;
                    continue;
                }
                let req_len = entry.size.min(CHUNK_SIZE) as u32;
                self.next_stream_id = self.next_stream_id.wrapping_add(1).max(1);
                active.current_stream_id = self.next_stream_id;
                let stream_id = active.current_stream_id;
                let list_index = entry.index;
                let name = entry.name.clone();
                let done = active.done_bytes;
                let total = active.total_bytes;
                active.current = Some((entry, file, 0));
                let payload = serde_json::json!({
                    "status": "downloading",
                    "name": name,
                    "pct": if total > 0 { ((done * 100) / total) as i32 } else { 0 },
                    "done": done,
                    "total": total,
                })
                .to_string();
                emit("remote_clip_file_progress", &payload);
                send_range_request(peer, stream_id, list_index, 0, req_len).await;
                return;
            }
        }
    }
}

#[cfg(target_os = "android")]
async fn send_range_request(
    peer: &mut Stream,
    stream_id: i32,
    list_index: i32,
    offset: u64,
    req_len: u32,
) {
    let msg = Message {
        union: Some(message::Union::Cliprdr(Cliprdr {
            union: Some(cliprdr::Union::FileContentsRequest(
                CliprdrFileContentsRequest {
                    stream_id,
                    list_index,
                    dw_flags: FILECONTENTS_RANGE,
                    n_position_low: (offset & 0xffff_ffff) as i32,
                    n_position_high: (offset >> 32) as i32,
                    cb_requested: req_len as i32,
                    ..Default::default()
                },
            )),
            ..Default::default()
        })),
        ..Default::default()
    };
    allow_err!(peer.send(&msg).await);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_file_group_descriptor_w() {
        let mut buf = vec![0u8; 4 + FILE_DESCRIPTOR_W_SIZE];
        buf[0..4].copy_from_slice(&1u32.to_le_bytes());
        let base = 4;
        buf[base + 68..base + 72].copy_from_slice(&12345u32.to_le_bytes());
        let name: Vec<u16> = "demo\\hello.txt".encode_utf16().collect();
        for (idx, unit) in name.iter().enumerate() {
            buf[base + 72 + idx * 2..base + 74 + idx * 2].copy_from_slice(&unit.to_le_bytes());
        }
        let files = parse_file_group_descriptor_w(&buf);
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].name, "demo\\hello.txt");
        assert_eq!(files[0].size, 12345);
        assert!(!files[0].is_dir);
    }
}
