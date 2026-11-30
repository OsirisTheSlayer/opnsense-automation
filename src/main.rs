use std::{env, sync::Arc, time::Duration};

use axum::{
    extract::{Path, State},
    http::StatusCode,
    response::Html,
    routing::{get, patch, post},
    Json, Router,
};
use serde::Deserialize;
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
}

type Shared = Arc<AppState>;
type ApiErr = (StatusCode, String);

fn bad(e: opnsense::Error) -> ApiErr {
    (StatusCode::BAD_GATEWAY, e.to_string())
}

async fn refresh(state: &AppState) -> opnsense::Result<()> {
    let fetched = state.client.get_entries().await?;
    *state.entries.write().await = fetched;
    Ok(())
}

#[tokio::main]
async fn main() {
    let url = env::var("OPNSENSE_URL").expect("OPNSENSE_URL must be set");
    let key = env::var("OPNSENSE_KEY").expect("OPNSENSE_KEY must be set");
    let secret = env::var("OPNSENSE_SECRET").expect("OPNSENSE_SECRET must be set");
    let insecure = env::var("OPNSENSE_INSECURE").map(|v| v == "true").unwrap_or(false);

    let state: Shared = Arc::new(AppState {
        client: opnsense::Client::new(&url, key, secret, insecure).expect("HTTP client"),
        entries: RwLock::new(Vec::new()),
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