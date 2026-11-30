from django.http import HttpResponse
from django.urls import include, path


def health(request):
    return HttpResponse(status=200)


urlpatterns = [
    path("up", health),
    path("foo", health),
    path("api/v1/", include("chirps.urls")),
]
