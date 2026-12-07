use super::{ApiError, ApiResult, Auth, Team, broker_exchange, proof, random_proof};
use axum::{
    Json,
    extract::{Query, State},
    http::{HeaderMap, HeaderValue, Method, StatusCode, header, request::Parts},
    response::{Html, IntoResponse, Redirect, Response},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use reqwest::Url;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use uuid::Uuid;

const SESSION: &str = "__Host-kowrk-session";
const LOGIN: &str = "__Host-kowrk-login";
const FLAGS: &str = "Path=/; Secure; HttpOnly; SameSite=Lax";
pub(super) const CLEAR_SESSION: &str =
    "__Host-kowrk-session=; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=0";

pub(super) fn origin() -> anyhow::Result<String> {
    let url = Url::parse(
        &std::env::var("KOWRK_WEB_ORIGIN").unwrap_or_else(|_| "https://meet.gdmuz.com".into()),
    )?;
    let local = matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    anyhow::ensure!(
        url.host_str().is_some()
            && (url.scheme() == "https" || local && url.scheme() == "http")
            && url.username().is_empty()
            && url.password().is_none()
            && url.path() == "/"
            && url.query().is_none()
            && url.fragment().is_none(),
        "KOWRK_WEB_ORIGIN must be an HTTPS origin (HTTP only for loopback)"
    );
    Ok(url.origin().ascii_serialization())
}

fn cookie<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(';'))
        .filter_map(|entry| entry.trim().split_once('='))
        .find_map(|(key, value)| (key == name).then_some(value))
}

pub(super) fn session_token<'a>(parts: &'a Parts, origin: &str) -> ApiResult<&'a str> {
    let token = cookie(&parts.headers, SESSION).ok_or_else(ApiError::unauthorized)?;
    let path = parts.uri.path();
    let allowed = match (parts.method.clone(), path) {
        (Method::GET | Method::HEAD, "/v1/session/current" | "/v1/users" | "/v1/events")
        | (Method::DELETE, "/v1/session")
        | (Method::POST, "/v1/conversations/direct") => true,
        (Method::POST, path) => path
            .strip_prefix("/v1/conversations/")
            .and_then(|path| path.strip_suffix("/ring"))
            .is_some_and(|id| Uuid::parse_str(id).is_ok()),
        _ => false,
    };
    if !allowed {
        return Err(ApiError(
            StatusCode::FORBIDDEN,
            "В Safari доступны только звонки",
        ));
    }
    if (!matches!(parts.method, Method::GET | Method::HEAD) || path == "/v1/events")
        && parts
            .headers
            .get(header::ORIGIN)
            .and_then(|h| h.to_str().ok())
            != Some(origin)
    {
        return Err(ApiError(StatusCode::FORBIDDEN, "Запрос с другого сайта"));
    }
    Ok(token)
}

fn redirect(to: &str, cookies: &[String]) -> Response {
    let mut response = Redirect::to(to).into_response();
    let headers = response.headers_mut();
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    headers.insert(
        header::REFERRER_POLICY,
        HeaderValue::from_static("no-referrer"),
    );
    for cookie in cookies {
        headers.append(
            header::SET_COOKIE,
            cookie.parse().expect("generated cookie"),
        );
    }
    response
}

pub(super) async fn login(State(team): State<Team>) -> ApiResult<Response> {
    let identity = team.identity.as_ref().ok_or_else(ApiError::unavailable)?;
    let state = random_proof();
    let verifier = random_proof();
    let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
    let mut url = identity
        .endpoint
        .join("authorize")
        .map_err(ApiError::internal)?;
    url.query_pairs_mut()
        .append_pair("client", "web")
        .append_pair("state", &state)
        .append_pair("code_challenge", &challenge);
    Ok(redirect(
        url.as_str(),
        &[format!("{LOGIN}={state}.{verifier}; {FLAGS}; Max-Age=600")],
    ))
}

#[derive(Deserialize)]
pub(super) struct Callback {
    code: String,
    state: String,
}

pub(super) async fn callback(
    State(team): State<Team>,
    headers: HeaderMap,
    Query(body): Query<Callback>,
) -> ApiResult<Response> {
    let (state, verifier) = cookie(&headers, LOGIN)
        .and_then(|value| value.split_once('.'))
        .filter(|(state, verifier)| proof(state, 43, 43) && proof(verifier, 43, 43))
        .ok_or_else(|| ApiError::bad("Начните вход заново с /mobile"))?;
    if body.state != state || !proof(&body.code, 43, 43) {
        return Err(ApiError::bad("Неверная попытка входа"));
    }
    let session = broker_exchange(
        &team,
        serde_json::json!({ "client": "web", "code": body.code, "verifier": verifier }),
        super::db::SessionLifetime::Temporary,
    )
    .await?;
    Ok(redirect(
        "/mobile",
        &[
            format!("{LOGIN}=; {FLAGS}; Max-Age=0"),
            format!("{SESSION}={}; {FLAGS}", session.token),
        ],
    ))
}

pub(super) async fn current(auth: Auth) -> impl IntoResponse {
    ([(header::CACHE_CONTROL, "no-store")], Json(auth.user))
}

pub(super) async fn page() -> impl IntoResponse {
    (
        [
            (header::CACHE_CONTROL, "no-store"),
            (header::REFERRER_POLICY, "no-referrer"),
            (
                header::CONTENT_SECURITY_POLICY,
                "default-src 'none'; script-src 'self' https://cdn.jsdelivr.net; connect-src 'self' wss: https: ws://127.0.0.1:* http://127.0.0.1:*; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'",
            ),
            (
                header::HeaderName::from_static("permissions-policy"),
                "microphone=(self), camera=()",
            ),
        ],
        Html(include_str!("../../web/mobile.html")),
    )
}

pub(super) async fn script() -> impl IntoResponse {
    (
        [
            (header::CONTENT_TYPE, "text/javascript; charset=utf-8"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        include_str!("../../web/mobile.js"),
    )
}
