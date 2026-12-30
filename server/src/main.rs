use std::{net::SocketAddr, process::ExitCode, time::Duration};

use photo_server::{
    config::Config, error::Error, invite, jobs, mirror, orphans, recover, repair, routes,
    state::App, types::now,
};

const USAGE: &str = "usage: server [command]

  serve            answer requests (default)
  invite <email>   invite someone and print the code
  register-code <email>
                   without mail: print the code for creating an account, valid 10 minutes
  recover [--with-deleted]
                   rebuild an empty database from the storage, on request together with
                   what a second copy keeps after it was deleted
  claim-code <account id> <email>
                   without mail: print the code for taking back an account after recover
  resync           after restoring a database backup: ends all sessions, and all apps sync
                   from the start
  mirror           update the second copy once
  orphans          list files that the database does not know and that nobody deleted
  orphans --delete <code>
                   remove exactly the list that was shown with this code
  healthcheck      ask the running server whether it is well

Settings come from the environment, see .env.example.";

#[tokio::main]
async fn main() -> ExitCode {
    let filter = tracing_subscriber::EnvFilter::try_from_env("PHOTOS_LOG")
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info,sqlx=warn"));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_ansi(false)
        // Standard output belongs to the answers of the commands.
        .with_writer(std::io::stderr)
        .init();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match run(&args).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            ExitCode::FAILURE
        }
    }
}

fn text(error: Error) -> String {
    error.to_string()
}

async fn run(args: &[&str]) -> Result<(), String> {
    match args {
        ["help" | "--help" | "-h"] => println!("{USAGE}"),
        [] | ["serve"] => serve(Config::from_env()?).await?,
        ["healthcheck"] => healthcheck(&Config::from_env()?).await?,
        ["invite", email] => {
            let app = App::new(Config::from_env()?).await.map_err(text)?;
            println!("{}", invite::invite(&app, email).await.map_err(text)?);
        }
        ["register-code", email] => {
            let app = App::new(Config::from_env()?).await.map_err(text)?;
            println!(
                "{}",
                invite::register_code(&app, email).await.map_err(text)?
            );
        }
        // Without quotes the shell makes several arguments of a number with spaces.
        ["claim-code", account @ .., email] if !account.is_empty() => {
            let app = App::new(Config::from_env()?).await.map_err(text)?;
            let code = invite::claim_code(&app, &account.concat(), email).await;
            println!("{}", code.map_err(text)?);
        }
        ["recover", options @ ..] if matches!(options, [] | ["--with-deleted"]) => {
            let app = App::new(Config::from_env()?).await.map_err(text)?;
            let report = recover::recover(&app, !options.is_empty())
                .await
                .map_err(text)?;
            println!(
                "{} accounts, {} files, {} albums, {} album entries, {} records, {} left out",
                report.accounts,
                report.files,
                report.albums,
                report.entries,
                report.records,
                report.skipped
            );
            if report.deleted > 0 {
                println!(
                    "{} files were deleted before the loss and stay out. To bring them back, \
                     start over with an empty database and --with-deleted.",
                    report.deleted
                );
            }
            println!("Everyone now takes back their account with their recovery key.");
        }
        ["resync"] => {
            let app = App::new(Config::from_env()?).await.map_err(text)?;
            let count = recover::resync(&app).await.map_err(text)?;
            println!(
                "{count} accounts start over, and everyone has to sign in again.\n\
                 The backup also brought back what was changed since then. Tell everyone who \
                 changed their password after the backup to do it again, because the old one is \
                 valid now. Links that were deleted after the backup work again, their owners \
                 have to delete them once more. Run `server orphans` to see whether accounts or \
                 photos are newer than the backup."
            );
        }
        ["mirror"] => {
            let app = App::new(Config::from_env()?).await.map_err(text)?;
            let target = app.mirror.as_ref().ok_or("PHOTOS_MIRROR is not set")?;
            let report = mirror::run(&app, target, app.config.mirror_delete_after)
                .await
                .map_err(text)?;
            println!(
                "{} copied, {} deleted, {} waiting to be deleted",
                report.copied, report.deleted, report.waiting
            );
            if report.unclear > 0 {
                println!(
                    "{} files are only in the second copy although nobody deleted them, or it \
                     belongs to another database. Nothing there is deleted until you decide, \
                     see `server orphans`.",
                    report.unclear
                );
            }
            if report.failed + report.lost > 0 {
                return Err(format!(
                    "the second copy is not complete: {} not copied, {} missing or damaged in \
                     the main storage, see the log",
                    report.failed, report.lost
                ));
            }
        }
        ["orphans"] => {
            let app = App::new(Config::from_env()?).await.map_err(text)?;
            list_orphans(&app).await.map_err(text)?;
        }
        ["orphans", "--delete", code] => {
            let app = App::new(Config::from_env()?).await.map_err(text)?;
            delete_orphans(&app, code).await?;
        }
        _ => return Err(USAGE.to_owned()),
    }
    Ok(())
}

const IN_STORAGE: &str = "storage";
const IN_COPY: &str = "second copy";

fn show(place: &str, files: &orphans::Files) {
    if files.is_empty() {
        println!("Nothing is left over in the {place}.");
        return;
    }
    println!("In the {place}, unknown to the database and not deleted by anyone:\n");
    for (name, (count, bytes)) in orphans::grouped(files) {
        println!("  {name}  {count} files, {bytes} bytes");
    }
    let bytes: u64 = files.iter().map(|(_, size)| size).sum();
    println!("\n  {} files, {bytes} bytes", files.len());
    println!(
        "  Remove them: server orphans --delete {}\n",
        orphans::code(place, files)
    );
}

async fn list_orphans(app: &App) -> Result<(), Error> {
    if recover::storage_is_missing(app).await? || recover::needs_recovery(app).await? {
        return Err(Error::internal(
            "either the database or the storage is empty. Bring back what is missing first",
        ));
    }
    let here = orphans::in_storage(app, now()).await?;
    show(IN_STORAGE, &here);
    let mut any = !here.is_empty();
    if let Some(copy) = &app.mirror {
        let there = mirror::unclear(app, copy).await?;
        show(IN_COPY, &there);
        any |= !there.is_empty();
    }
    if any {
        println!(
            "These can be photos that only the database lost. If you have a newer backup of the \
             database, or if you are not sure, keep them. What you remove from the second copy \
             still waits there for {} days. Files younger than two days are not listed.",
            app.config.mirror_delete_after / photo_server::types::DAY
        );
    }
    Ok(())
}

async fn delete_orphans(app: &App, code: &str) -> Result<(), String> {
    let here = orphans::in_storage(app, now()).await.map_err(text)?;
    if !here.is_empty() && orphans::code(IN_STORAGE, &here) == code {
        let removed = orphans::remove(app, &here).await.map_err(text)?;
        println!("{removed} of {} files removed", here.len());
        return Ok(());
    }
    if let Some(copy) = &app.mirror {
        let there = mirror::unclear(app, copy).await.map_err(text)?;
        if !there.is_empty() && orphans::code(IN_COPY, &there) == code {
            mirror::give_up(app, copy, &there).await.map_err(text)?;
            println!("{} files now wait to be deleted", there.len());
            return Ok(());
        }
    }
    Err(
        "The code does not match what is there now. Run `server orphans` and look again."
            .to_owned(),
    )
}

async fn serve(config: Config) -> Result<(), String> {
    let listen = config.listen;
    if config.public_url.scheme() == "http" {
        tracing::warn!("PHOTOS_PUBLIC_URL is not https, tokens can be read on the way");
    }
    if config.smtp.is_none() {
        tracing::warn!(
            log_codes = config.log_codes,
            "no mail server is configured, codes cannot be sent"
        );
    }
    if config.source_url.is_none() {
        tracing::warn!("PHOTOS_SOURCE_URL is not set, the AGPL asks for a link to the source");
    }
    let app = App::new(config).await.map_err(text)?;
    if recover::storage_is_missing(&app).await.map_err(text)? {
        return Err(
            "The database contains accounts, but the storage is empty. Check PHOTOS_STORAGE and \
             whether the disk is mounted, or copy the storage back first."
                .to_owned(),
        );
    }
    if let Some(mirror) = &app.mirror {
        match mirror::is_same(&app.store, mirror).await {
            Ok(false) => {}
            Ok(true) => {
                return Err(
                    "PHOTOS_MIRROR leads to the same place as PHOTOS_STORAGE. If the second copy \
                     is now the main storage, remove PHOTOS_MIRROR or choose a new place."
                        .to_owned(),
                );
            }
            Err(error) => tracing::error!(%error, "the second copy cannot be reached"),
        }
    }
    let mut is_lost = recover::needs_recovery(&app).await.map_err(text)?;
    if is_lost {
        // This may be all that is left of a first registration.
        repair::run_pending(&app, 0).await.map_err(text)?;
        is_lost = recover::needs_recovery(&app).await.map_err(text)?;
    }
    if is_lost {
        return Err(
            "The storage contains accounts, but the database is empty. Run `server recover` to \
             bring them back, or choose an empty storage."
                .to_owned(),
        );
    }
    tokio::spawn(jobs::run(app.clone()));
    let listener = tokio::net::TcpListener::bind(listen)
        .await
        .map_err(|error| format!("cannot listen on {listen}: {error}"))?;
    tracing::info!(%listen, "ready");
    let (stop, mut stopped) = tokio::sync::watch::channel(());
    let service = routes::router(app).into_make_service_with_connect_info::<SocketAddr>();
    let server = axum::serve(listener, service).with_graceful_shutdown(async move {
        shutdown_signal().await;
        drop(stop);
    });
    tokio::select! {
        result = async { server.await } => result.map_err(|error| error.to_string()),
        // Apps that wait for changes would otherwise hold up the end for half a minute.
        () = async {
            while stopped.changed().await.is_ok() {}
            tokio::time::sleep(Duration::from_secs(8)).await;
        } => Ok(()),
    }
}

async fn shutdown_signal() {
    let interrupt = async {
        if tokio::signal::ctrl_c().await.is_err() {
            std::future::pending::<()>().await;
        }
    };
    #[cfg(unix)]
    let terminate = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut signal) => {
                signal.recv().await;
            }
            Err(_) => std::future::pending().await,
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();
    tokio::select! {
        () = interrupt => {}
        () = terminate => {}
    }
}

async fn healthcheck(config: &Config) -> Result<(), String> {
    let url = format!("http://127.0.0.1:{}/healthz", config.listen.port());
    let response = reqwest::Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(5))
        .build()
        .map_err(|error| error.to_string())?
        .get(url)
        .send()
        .await
        .map_err(|error| error.to_string())?;
    if response.status().is_success() {
        Ok(())
    } else {
        Err(format!("the server answered {}", response.status()))
    }
}
