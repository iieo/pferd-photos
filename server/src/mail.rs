use lettre::{
    AsyncSmtpTransport, AsyncTransport, Message, Tokio1Executor,
    message::{Mailbox, header::ContentType},
};

use crate::{
    config::Config,
    error::{Error, Result},
};

#[derive(Clone)]
pub enum Mailer {
    Smtp {
        transport: AsyncSmtpTransport<Tokio1Executor>,
        from: Mailbox,
    },
    /// Only with `PHOTOS_DEV_LOG_CODES`.
    Log,
    Off,
}

impl Mailer {
    pub fn new(config: &Config) -> Result<Self> {
        let Some(smtp) = &config.smtp else {
            return Ok(if config.log_codes {
                Self::Log
            } else {
                Self::Off
            });
        };
        // The error could quote the address, which contains the password.
        let transport = AsyncSmtpTransport::<Tokio1Executor>::from_url(&smtp.url)
            .map_err(|_| Error::internal("PHOTOS_SMTP_URL is not valid"))?
            .timeout(Some(std::time::Duration::from_secs(20)))
            .build();
        let from = smtp
            .from
            .parse()
            .map_err(|_| Error::internal("PHOTOS_SMTP_FROM is not valid"))?;
        Ok(Self::Smtp { transport, from })
    }

    /// Runs in the background, so the time a response takes does not show whether a mail was
    /// sent.
    pub fn send(&self, to: &str, subject: String, text: String) {
        let (mailer, to) = (self.clone(), to.to_owned());
        tokio::spawn(async move {
            if let Err(error) = mailer.deliver(&to, subject, text).await {
                tracing::error!(%error, "an email could not be sent");
            }
        });
    }

    pub async fn deliver(&self, to: &str, subject: String, text: String) -> Result<()> {
        match self {
            Self::Off => Err(Error::internal("no mail server is configured")),
            Self::Log => {
                tracing::warn!(to, subject, "email instead of sending it:\n{text}");
                Ok(())
            }
            Self::Smtp { transport, from } => {
                let to = to
                    .parse()
                    .map_err(|_| Error::internal("a stored address is not valid"))?;
                let message = Message::builder()
                    .from(from.clone())
                    .to(to)
                    .subject(subject)
                    .header(ContentType::TEXT_PLAIN)
                    .body(text)
                    .map_err(Error::internal)?;
                transport
                    .send(message)
                    .await
                    .map_err(|_| Error::internal("the mail server refused the message"))?;
                Ok(())
            }
        }
    }
}
