use laravel::Application;
use laravel::foundation::ApplicationBuilder;

use crate::routes;

pub fn configure() -> ApplicationBuilder {
    Application::configure()
        .with_migrations(laravel::db::migrations!("database/migrations"))
        .with_routing(|routing, _| {
            routing
                .api(routes::api::routes)
                .api_prefix("/api/v1")
                .routes(|route| {
                    route.get("/up", async || laravel::http::StatusCode::OK);
                    route.get("/foo", async || laravel::http::StatusCode::OK);
                });
        })
}
