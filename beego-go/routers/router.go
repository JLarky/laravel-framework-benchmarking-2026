package routers

import (
	"net/http"

	"chirper-beego/controllers"

	"github.com/beego/beego/v2/server/web"
	"github.com/beego/beego/v2/server/web/context"
)

func init() {
	web.Router("/api/v1/chirps", &controllers.ChirpController{}, "get:List")
	web.Router("/api/v1/chirps/:id", &controllers.ChirpController{}, "get:Show")
	web.Get("/up", func(ctx *context.Context) {
		ctx.Output.SetStatus(http.StatusOK)
	})
	web.Get("/foo", func(ctx *context.Context) {
		ctx.Output.SetStatus(http.StatusOK)
	})
}
