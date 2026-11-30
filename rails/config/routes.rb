Rails.application.routes.draw do
  get "up", to: "health#show"
  get "foo", to: "health#show"

  namespace :api, defaults: { format: :json } do
    namespace :v1 do
      resources :chirps, only: %i[index show]
    end
  end
end
