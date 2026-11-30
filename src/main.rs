use std::{env, sync::Arc, time::Duration};

use axum::{
    extract::{Path, Request, State},
    http::{header, HeaderMap, StatusCode},
    middleware::{self, Next},
    response::{Html, IntoResponse, Response},
    routing::{get, patch, post},
    Json, Router,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Deserialize;
use subtle::ConstantTimeEq;
use tokio::sync::RwLock;

mod opnsense;
use opnsense::Entry;

#[derive(Deserialize)]
struct StaticMapping {
    mac: String,
    address: String,
    #[serde(default)]
    hostname: String,
}

#[derive(Deserialize)]
struct UpdateRequest {
    address: Option<String>,
    hostname: Option<String>,
}

struct AppState {
    client: opnsense::Client,
    entries: RwLock<Vec<Entry>>,
    auth_username: String,
    auth_password: String,
}

type Shared = Arc<AppState>;
type ApiErr = (StatusCode, String);

fn bad(e: opnsense::Error) -> ApiErr {
    (StatusCode::BAD_GATEWAY, e.to_string())
}

fn is_https_url(url: &str) -> bool {
    url.to_ascii_lowercase().starts_with("https://")
}

async fn refresh(state: &AppState) -> opnsense::Result<()> {
    let fetched = state.client.get_entries().await?;
    *state.entries.write().await = fetched;
    Ok(())
}

fn is_authenticated(headers: &HeaderMap, username: &str, password: &str) -> bool {
    let Some(value) = headers
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
    else {
        return false;
    };
    let Some((scheme, credentials)) = value.split_once(' ') else {
        return false;
    };
    if !scheme.eq_ignore_ascii_case("Basic") {
        return false;
    }

    let Ok(decoded) = STANDARD.decode(credentials) else {
        return false;
    };
    let Ok(decoded) = String::from_utf8(decoded) else {
        return false;
    };
    let Some((supplied_username, supplied_password)) = decoded.split_once(':') else {
        return false;
    };

    let username_matches = supplied_username == username;
    let password_matches = bool::from(supplied_password.as_bytes().ct_eq(password.as_bytes()));
    username_matches & password_matches & (supplied_password.len() == password.len())
}

async fn require_auth(State(state): State<Shared>, request: Request, next: Next) -> Response {
    if is_authenticated(
        request.headers(),
        &state.auth_username,
        &state.auth_password,
    ) {
        next.run(request).await
    } else {
        (
            StatusCode::UNAUTHORIZED,
            [(
                header::WWW_AUTHENTICATE,
                r#"Basic realm="OPNsense Automation", charset="UTF-8""#,
            )],
            "Authentication required",
        )
            .into_response()
    }
}

#[tokio::main]
async fn main() {
    let url = env::var("OPNSENSE_URL").expect("OPNSENSE_URL must be set");
    assert!(is_https_url(&url), "OPNSENSE_URL must use HTTPS");
    let key = env::var("OPNSENSE_KEY").expect("OPNSENSE_KEY must be set");
    let secret = env::var("OPNSENSE_SECRET").expect("OPNSENSE_SECRET must be set");
    let auth_username = env::var("APP_USERNAME").expect("APP_USERNAME must be set");
    let auth_password = env::var("APP_PASSWORD").expect("APP_PASSWORD must be set");
    assert!(
        !auth_username.is_empty()
            && !auth_username.contains(':')
            && auth_password.len() >= 16,
        "APP_USERNAME must be non-empty and contain no colon; APP_PASSWORD must be at least 16 bytes"
    );

    let state: Shared = Arc::new(AppState {
        client: opnsense::Client::new(&url, key, secret).expect("HTTP client"),
        entries: RwLock::new(Vec::new()),
        auth_username,
        auth_password,
    });

    let bg = state.clone();
    tokio::spawn(async move {
        loop {
            if let Err(e) = refresh(&bg).await {
                eprintln!("refresh failed: {e}");
            }
            tokio::time::sleep(Duration::from_secs(30)).await;
        }
    });

    let app = Router::new()
        .route("/", get(index))
        .route("/leases", get(list_entries))
        .route("/refresh", post(manual_refresh))
        .route("/static-mappings", post(create_static_mapping))
        .route(
            "/static-mappings/{id}",
            patch(edit_static_mapping).delete(delete_static_mapping),
        )
        .layer(middleware::from_fn_with_state(state.clone(), require_auth))
        .with_state(state);

    let listener = tokio::net::TcpListener::bind("0.0.0.0:3000").await.unwrap();
    axum::serve(listener, app).await.unwrap();
}

async fn index() -> Html<&'static str> {
    Html(include_str!("index.html"))
}

async fn list_entries(State(s): State<Shared>) -> Json<Vec<Entry>> {
    Json(s.entries.read().await.clone())
}

async fn manual_refresh(State(s): State<Shared>) -> Result<StatusCode, ApiErr> {
    refresh(&s).await.map_err(bad)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn create_static_mapping(
    State(s): State<Shared>,
    Json(m): Json<StaticMapping>,
) -> Result<StatusCode, ApiErr> {
    s.client.create_reservation(&m.mac, &m.address, &m.hostname).await.map_err(bad)?;
    refresh(&s).await.map_err(bad)?;
    Ok(StatusCode::CREATED)
}

async fn edit_static_mapping(
    State(s): State<Shared>,
    Path(id): Path<String>,
    Json(req): Json<UpdateRequest>,
) -> Result<StatusCode, ApiErr> {
    s.client.update_reservation(&id, req.address, req.hostname).await.map_err(bad)?;
    refresh(&s).await.map_err(bad)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn delete_static_mapping(
    State(s): State<Shared>,
    Path(id): Path<String>,
) -> Result<StatusCode, ApiErr> {
    s.client.delete_reservation(&id).await.map_err(bad)?;
    refresh(&s).await.map_err(bad)?;
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;

    #[test]
    fn basic_auth_requires_matching_credentials() {
        let mut headers = HeaderMap::new();
        assert!(!is_authenticated(&headers, "admin", "secret"));

        let encoded = STANDARD.encode("admin:secret");
        headers.insert(
            header::AUTHORIZATION,
            HeaderValue::from_str(&format!("Basic {encoded}")).unwrap(),
        );
        assert!(is_authenticated(&headers, "admin", "secret"));
        assert!(!is_authenticated(&headers, "admin", "wrong"));
        assert!(!is_authenticated(&headers, "other", "secret"));
    }

    #[test]
    fn opnsense_url_must_use_https() {
        assert!(is_https_url("https://firewall.example"));
        assert!(is_https_url("HTTPS://firewall.example"));
        assert!(!is_https_url("http://firewall.example"));
    }
}
