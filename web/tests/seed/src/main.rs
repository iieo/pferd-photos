//! The person who shares, for the browser tests of the web page: an account that is driven
//! by lines of JSON. Only for tests, against a server on this machine.
//!
//! Usage: `web-seed <server url> <server log>`

use std::{
    path::Path,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use photo_client::*;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, stdin, stdout};

type Outcome<T> = std::result::Result<T, String>;

fn text(value: &Value, field: &str) -> Outcome<String> {
    value[field]
        .as_str()
        .map(str::to_owned)
        .ok_or_else(|| format!("{field} is missing"))
}

fn debug(error: impl std::fmt::Debug) -> String {
    format!("{error:?}")
}

async fn code_from_log(log: &str, email: &str) -> Outcome<String> {
    for _ in 0..100 {
        let content = std::fs::read_to_string(log).map_err(debug)?;
        let code = content.rfind(email).and_then(|at| {
            content[at + email.len()..]
                .split(|c: char| !c.is_ascii_digit())
                .find(|part| part.len() == 6)
                .map(str::to_owned)
        });
        if let Some(code) = code {
            return Ok(code);
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    Err("no code in the log".to_owned())
}

async fn register(url: &str, log: &str, directory: &Path) -> Outcome<Session> {
    let path = |name: &str| directory.join(name).to_string_lossy().into_owned();
    let config = ClientConfig {
        server_url: url.to_owned(),
        data_dir: path("data"),
        cache_dir: path("cache"),
        device_name: "Test".to_owned(),
        app_version: "1.0".to_owned(),
        allow_http: true,
    };
    let connection = Connection::new(&config).map_err(debug)?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(debug)?;
    let email = format!("web-{}-{}@example.org", std::process::id(), now.as_nanos());
    connection
        .request_email_code(&email, CodePurpose::Register)
        .await
        .map_err(debug)?;
    let proof = RegistrationProof::EmailCode {
        code: code_from_log(log, &email).await?,
    };
    let new = connection
        .register(&email, proof, None, "correct horse battery".to_owned())
        .await
        .map_err(debug)?;
    Ok(new.session)
}

fn upload_request(file: &Value, album: &str, directory: &Path) -> Outcome<UploadRequest> {
    let read = |field: &str| {
        file[field]
            .as_str()
            .map(|path| std::fs::read(path).map_err(debug))
            .transpose()
    };
    let number = |field: &str| file[field].as_u64().and_then(|n| u32::try_from(n).ok());
    // The client deletes this file after the upload.
    let small_video_path = file["small"]
        .as_str()
        .map(|path| {
            let copy = directory.join("small-video");
            std::fs::copy(path, &copy).map_err(debug)?;
            Ok::<_, String>(copy.to_string_lossy().into_owned())
        })
        .transpose()?;
    let is_video = file["media"] == "video";
    Ok(UploadRequest {
        path: text(file, "path")?,
        delete_when_done: false,
        name: text(file, "name")?,
        mime: text(file, "mime")?,
        kind: if is_video {
            FileKind::Video
        } else {
            FileKind::Photo
        },
        taken_at: file["taken_at"].as_i64().ok_or("taken_at is missing")?,
        tz_offset_min: Some(120),
        width: number("width").unwrap_or(1),
        height: number("height").unwrap_or(1),
        duration_ms: number("duration_ms"),
        camera: file["camera"].as_str().map(|model| Camera {
            make: Some("Testcam".to_owned()),
            model: Some(model.to_owned()),
            lens: None,
        }),
        // Must never reach a visitor.
        location: Some(Location {
            lat: 48.137,
            lon: 11.575,
            alt: None,
            place: Some("Geheimort".to_owned()),
        }),
        tiny: Some(vec![0x55, 0x08, 0x12, 0x1d, 0x80, 0x37]),
        thumbnail: read("thumbnail")?.ok_or("thumbnail is missing")?,
        preview: read("preview")?,
        small_video_path,
        album_ids: vec![album.to_owned()],
        file_id: file["file_id"].as_str().map(str::to_owned),
        caption: None,
        saved_edit: None,
        live_partner_id: file["live_partner_id"].as_str().map(str::to_owned),
        local_id: None,
    })
}

async fn answer(session: &Session, command: &Value, directory: &Path) -> Outcome<Value> {
    match text(command, "do")?.as_str() {
        "album" => {
            let id = session
                .create_album(&text(command, "name")?)
                .await
                .map_err(debug)?;
            Ok(json!({"id": id}))
        }
        "id" => Ok(json!({"id": session.new_id().map_err(debug)?})),
        "upload" => {
            let album = text(command, "album")?;
            let mut ids = Vec::new();
            for file in command["files"].as_array().ok_or("files are missing")? {
                let request = upload_request(file, &album, directory)?;
                let caption = file["caption"].as_str().map(str::to_owned);
                match session.queue_upload(request).await.map_err(debug)? {
                    Queued::Upload { file_id, .. } | Queued::AlreadyThere { file_id, .. } => {
                        ids.push((file_id, caption));
                    }
                }
            }
            let summary = session.run_uploads(None).await.map_err(debug)?;
            if summary.failed + summary.blocked > 0 {
                return Err(debug(session.uploads()));
            }
            for (id, caption) in &ids {
                if let Some(caption) = caption {
                    let edit = FileEdit {
                        caption: Some(caption.clone()),
                        ..FileEdit::default()
                    };
                    session
                        .edit_files(std::slice::from_ref(id), edit)
                        .await
                        .map_err(debug)?;
                }
            }
            let ids: Vec<String> = ids.into_iter().map(|(id, _)| id).collect();
            Ok(json!({"ids": ids}))
        }
        "link" => {
            let link = NewLink {
                label: "Test".to_owned(),
                password: command["password"].as_str().map(str::to_owned),
                expires_at: command["expires_at"].as_i64(),
                allow_upload: command["allow_upload"] == true,
                upload_limit: command["upload_limit"]
                    .as_u64()
                    .and_then(|n| u32::try_from(n).ok()),
            };
            let link = session
                .create_link(&text(command, "album")?, link, false)
                .await
                .map_err(debug)?;
            Ok(json!({"id": link.id, "url": link.url}))
        }
        "delete_link" => {
            session
                .delete_link(&text(command, "id")?)
                .await
                .map_err(debug)?;
            Ok(json!({}))
        }
        "trash" => {
            session
                .trash(&[text(command, "id")?])
                .await
                .map_err(debug)?;
            Ok(json!({}))
        }
        "inbox" => {
            let items = session.inbox().await.map_err(debug)?;
            let items: Vec<Value> = items
                .iter()
                .map(|item| {
                    json!({
                        "id": item.id, "name": item.name, "taken_at": item.taken_at,
                        "width": item.width, "height": item.height,
                    })
                })
                .collect();
            Ok(json!({"items": items}))
        }
        // Accepts a file from a guest and writes down what has arrived.
        "accept" => {
            let id = session
                .accept_inbox_file(&text(command, "id")?)
                .await
                .map_err(debug)?;
            let target = text(command, "target")?;
            let reader = session
                .open_media(&id, MediaKind::Original)
                .await
                .map_err(debug)?;
            let mut content = Vec::new();
            loop {
                let part = reader
                    .read(content.len() as u64, 1 << 20)
                    .await
                    .map_err(debug)?;
                if part.is_empty() {
                    break;
                }
                content.extend(part);
            }
            std::fs::write(&target, content).map_err(debug)?;
            let thumbnail = session.picture(&id, MediaKind::Thumbnail).await;
            if let Ok(bytes) = &thumbnail {
                std::fs::write(format!("{target}.thumbnail"), bytes).map_err(debug)?;
            }
            Ok(json!({"id": id, "has_thumbnail": thumbnail.is_ok()}))
        }
        "television" => {
            let found = session
                .find_television(&text(command, "code")?)
                .await
                .map_err(debug)?;
            session
                .show_on_television(&found, &text(command, "album")?)
                .await
                .map_err(debug)?;
            Ok(json!({"safety_code": found.safety_code}))
        }
        "stop_television" => {
            let found = session
                .find_television(&text(command, "code")?)
                .await
                .map_err(debug)?;
            session.stop_television(&found).await.map_err(debug)?;
            Ok(json!({}))
        }
        other => Err(format!("unknown command {other}")),
    }
}

#[tokio::main]
async fn main() -> std::result::Result<(), Box<dyn std::error::Error>> {
    let mut arguments = std::env::args().skip(1);
    let url = arguments.next().ok_or("server url is missing")?;
    let log = arguments.next().ok_or("server log is missing")?;
    let directory = tempfile::tempdir()?;
    let session = register(&url, &log, directory.path()).await?;
    let mut output = stdout();
    output.write_all(b"{\"ready\":true}\n").await?;
    output.flush().await?;
    let mut lines = BufReader::new(stdin()).lines();
    while let Some(line) = lines.next_line().await? {
        let answer = match serde_json::from_str(&line) {
            Ok(command) => answer(&session, &command, directory.path()).await,
            Err(error) => Err(debug(error)),
        };
        let reply = answer.unwrap_or_else(|error| json!({"error": error}));
        output.write_all(format!("{reply}\n").as_bytes()).await?;
        output.flush().await?;
    }
    Ok(())
}
