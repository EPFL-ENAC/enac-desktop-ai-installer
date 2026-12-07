use crate::types::{AppError, SmokeResult};
use crate::util;
use std::time::Duration;

const URL: &str = "https://inference-rcp.epfl.ch/v1/chat/completions";
const MODEL: &str = "epfl-aiaas/small";
const TIMEOUT: Duration = Duration::from_secs(60);
const DETAIL_LIMIT: usize = 300;

#[tauri::command]
pub async fn smoke_test(token: String) -> Result<SmokeResult, AppError> {
    let token = token.trim();
    let body = serde_json::json!({
        "model": MODEL,
        "messages": [{ "role": "user", "content": "Reply with the single word OK." }],
        "max_tokens": 16,
    });
    let response = util::client()?
        .post(URL)
        .bearer_auth(token)
        .json(&body)
        .timeout(TIMEOUT)
        .send()
        .await;
    Ok(match response {
        Ok(response) => {
            let status = response.status().as_u16();
            let text = response.text().await.unwrap_or_default();
            outcome(status, &text, token)
        }
        Err(e) => failed(format!("POST {URL} failed: {e}"), token),
    })
}

fn outcome(status: u16, body: &str, token: &str) -> SmokeResult {
    let reply: Option<serde_json::Value> = serde_json::from_str(body).ok();
    let choice = reply.as_ref().and_then(|reply| reply["choices"].get(0));
    match choice {
        Some(choice) if (200..300).contains(&status) => {
            let text = choice["message"]["content"].as_str().unwrap_or_default();
            SmokeResult {
                ok: true,
                detail: Some(util::mask_secret(
                    &format!("{MODEL} answered: {}", truncate(text.trim())),
                    Some(token),
                )),
                error: None,
            }
        }
        _ => failed(
            format!("{MODEL} returned HTTP {status}: {}", truncate(body.trim())),
            token,
        ),
    }
}

fn failed(message: String, token: &str) -> SmokeResult {
    SmokeResult {
        ok: false,
        detail: None,
        error: Some(util::mask_secret(&message, Some(token))),
    }
}

fn truncate(text: &str) -> String {
    match text.char_indices().nth(DETAIL_LIMIT) {
        Some((end, _)) => format!("{}...", &text[..end]),
        None => text.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn passes_on_a_reply_with_a_choice() {
        let result = outcome(
            200,
            r#"{"choices":[{"message":{"role":"assistant","content":"OK"}}]}"#,
            "sk-test",
        );
        assert!(result.ok);
        assert_eq!(
            result.detail.as_deref(),
            Some("epfl-aiaas/small answered: OK")
        );
    }

    #[test]
    fn fails_without_a_choice_or_on_an_error_status() {
        assert!(!outcome(200, r#"{"choices":[]}"#, "sk-test").ok);
        let denied = outcome(401, r#"{"error":"bad key sk-test"}"#, "sk-test");
        assert!(!denied.ok);
        let error = denied.error.unwrap();
        assert!(error.contains("HTTP 401"), "{error}");
        assert!(!error.contains("sk-test"), "{error}");
    }

    #[test]
    fn truncates_a_long_body() {
        let long = "x".repeat(DETAIL_LIMIT + 10);
        assert_eq!(truncate(&long).len(), DETAIL_LIMIT + 3);
        assert_eq!(truncate("short"), "short");
    }
}
