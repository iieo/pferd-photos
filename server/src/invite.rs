use crate::{
    error::{Error, Result},
    routes::accounts::{self, Purpose, invite_hash},
    state::App,
    types::{DAY, Id, email, now, random},
};

/// For servers without mail: the code that would otherwise be in the message.
pub async fn register_code(app: &App, address: &str) -> Result<String> {
    accounts::new_code(app, &email(address)?, Purpose::Register, None).await
}

/// The same for someone who takes back an account after `server recover`. The code works only
/// for this account, so the operator decides who gets which address. Apps show the number in
/// groups of four, so spaces do not matter.
pub async fn claim_code(app: &App, account: &str, address: &str) -> Result<String> {
    let account: String = account
        .chars()
        .filter(|c| !c.is_whitespace())
        .collect::<String>()
        .to_lowercase();
    let account: Id = account.parse()?;
    let email = email(address)?;
    let (waiting, taken): (bool, bool) = sqlx::query_as(
        "SELECT EXISTS (SELECT 1 FROM accounts WHERE id = $1 AND email IS NULL),
                EXISTS (SELECT 1 FROM accounts WHERE email = $2)",
    )
    .bind(account)
    .bind(&email)
    .fetch_one(&app.db)
    .await?;
    if !waiting {
        return Err(Error::conflict(
            "no recovered account with this ID is waiting",
        ));
    }
    if taken {
        return Err(Error::conflict("this address already has an account"));
    }
    accounts::new_code(app, &email, Purpose::Claim, Some(account)).await
}

const ALPHABET: &[u8; 32] = b"23456789ABCDEFGHJKLMNPQRSTUVWXYZ";

/// Creates an invitation for one address and returns its code. A new one replaces the old.
pub async fn invite(app: &App, address: &str) -> Result<String> {
    let email = email(address)?;
    let exists: bool =
        sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM accounts WHERE email = $1)")
            .bind(&email)
            .fetch_one(&app.db)
            .await?;
    if exists {
        return Err(Error::conflict("this address already has an account"));
    }
    let code: Vec<String> = random::<16>()?
        .chunks(4)
        .map(|group| {
            group
                .iter()
                .filter_map(|byte| ALPHABET.get(usize::from(byte % 32)))
                .map(|byte| char::from(*byte))
                .collect()
        })
        .collect();
    let code = code.join("-");
    sqlx::query(
        "INSERT INTO invites (code_hash, email, expires_at) VALUES ($1, $2, $3)
         ON CONFLICT (email) DO UPDATE
         SET code_hash = excluded.code_hash, expires_at = excluded.expires_at",
    )
    .bind(invite_hash(&code))
    .bind(&email)
    .bind(now() + 14 * DAY)
    .execute(&app.db)
    .await?;
    if app.config.smtp.is_some() {
        let (name, url) = (&app.config.name, &app.config.public_url);
        app.mailer
            .deliver(
                &email,
                name.clone(),
                format!(
                    "Du bist zu {name} eingeladen.\n\nServer: {url}\nEinladung: {code}\n\n\
                     Gib beides beim Anlegen deines Kontos in der App ein. Die Einladung gilt \
                     14 Tage.\n\nYou are invited to {name}.\n\nServer: {url}\nInvitation: \
                     {code}\n\nEnter both in the app when you create your account. The \
                     invitation is valid for 14 days.\n"
                ),
            )
            .await?;
    }
    Ok(code)
}
