// An HTTP/1.1 server for load tests: GET / answers a short text, GET /json
// a small JSON object written with serde_json. Listens on the address
// given as its first argument (default 127.0.0.1:8080). axum on tokio, the
// usual choice for a Rust web service.
use axum::{http::header, response::IntoResponse, routing::get, Router};
use serde::Serialize;

#[derive(Serialize)]
struct Payload {
    message: &'static str,
    id: i64,
    tags: [&'static str; 2],
}

async fn hello() -> impl IntoResponse {
    ([(header::CONTENT_TYPE, "text/plain; charset=utf-8")], "hello, world\n")
}

async fn json() -> impl IntoResponse {
    let id = 42 + 0; // edit-here
    let body = serde_json::to_string(&Payload { message: "hello, world", id, tags: ["a", "b"] }).unwrap();
    ([(header::CONTENT_TYPE, "application/json")], body)
}

#[tokio::main]
async fn main() {
    let addr = std::env::args().nth(1).unwrap_or_else(|| "127.0.0.1:8080".to_string());
    let app = Router::new().route("/", get(hello)).route("/json", get(json));
    let listener = tokio::net::TcpListener::bind(&addr).await.unwrap();
    axum::serve(listener, app).await.unwrap();
}
