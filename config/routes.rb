Rails.application.routes.draw do
  get "/robots.txt", to: "robots#show"
  get "/sitemap.xml", to: "sitemaps#show"
  # 各ブランドの nginx は /remote-assets/ を drafity の /assets_ok/ へ渡す。
  # コンパイル済みファイルの実体は public/assets にある。
  get "/assets_ok/*path", to: "public_asset_fallbacks#show", format: false

  devise_for :admins, skip: [:registrations], controllers: {
    sessions: "admins/sessions",
    passwords: "admins/passwords"
  }
  
  devise_for :clients, controllers: {
    sessions: "clients/sessions",
    registrations: "clients/registrations",
    passwords: "clients/passwords",
    omniauth_callbacks: "clients/omniauth_callbacks"
  }

  get "locale/:locale", to: "locales#update", as: :switch_locale, constraints: { locale: /ja|en/ }

  # --- 管理画面を /dashboard 配下に完全移行 ---
  namespace :dashboard do
    get 'setting', to: 'columns#setting'
    get 'management', to: 'columns#management'
    get 'trial_progress', to: 'columns#trial_progress'
    get 'start', to: 'onboarding#show', as: :start
    post 'start/service', to: 'onboarding#create_service', as: :start_service
    match 'start/suggest', to: 'onboarding#suggest_titles', via: [:get, :post], as: :start_suggest
    post 'start/title', to: 'onboarding#create_title', as: :start_title
    post 'start/generate', to: 'onboarding#generate', as: :start_generate
    
    get 'api_settings', to: 'clients#my_api_settings'
    patch 'api_settings', to: 'clients#update_my_api_settings'
    post 'api_settings/regenerate_api_key', to: 'clients#regenerate_my_api_key'
    get 'api_guide', to: 'api_guide#show'

    # Search Console連携（管理者のみ）
    get 'search_console', to: 'search_console#show', as: :search_console
    get 'search_console/connect', to: 'search_console#connect', as: :search_console_connect
    get 'search_console/callback', to: 'search_console#callback', as: :search_console_callback
    post 'search_console/import', to: 'search_console#import', as: :search_console_import
    delete 'search_console', to: 'search_console#destroy'

    resources :autonomous_runs, only: [:index, :new, :create, :show, :destroy] do
      member do
        post :approve_child_titles
        post :retry
        delete "children/:child_id", action: :destroy_child, as: :destroy_child
      end
      collection do
        patch :update_settings
      end
    end

    resources :columns do
      collection do
        get :drafts
        get :export
        get :image_generation
        get :generation_status
        get :generation_runs
        post :adopt_generation_run
        post :improve_generation_runs
        get :sidebar_badges
        post :bulk_generate_images
        get :check_bulk_image_count
        
        # JS側の GET "/dashboard/columns/suggest" を、コントローラーの suggest_titles メソッドへ繋ぐ
        get :suggest, to: 'columns#suggest_titles'
        
        post :create_from_suggestion
        post :bulk_create_from_suggestions
      end

      member do
        patch :remove_image
        patch :stop_generation
      end
    end

    resources :clients do
      member do
        get :api_settings
        patch :update_api_settings
        post :regenerate_api_key
      end
    end

    resources :service_genres, except: [:show] do
      collection do
        post :suggest_sub_categories
        post :quick_setup
        post :quick_create
      end
    end

    root to: "columns#index"

    resource :subscription, only: [:show, :update] do
      get :cancel_confirm
      post :cancel
    end
    resources :notifications
  end

  require 'sidekiq/web'
  authenticate :admin do
    mount Sidekiq::Web, at: "/sidekiq"
  end

  # --- Public marketing pages: / = ja, /en/... = English (API/dashboard/webhooks stay outside) ---
  # Must be declared before :genre/columns so "en" is never treated as a genre key.
  scope "/:locale", constraints: { locale: /en/ } do
    get "/", to: "tops#index", as: :localized_root
    get "plans", to: "plans#index", as: :localized_plans
    post "plans/select", to: "plans#select", as: :localized_select_plan
    get "tops", to: "tops#index", as: :localized_tops
    get "privacy", to: "tops#privacy", as: :localized_privacy
    get "tos", to: "tops#tos", as: :localized_tos
    get "specific", to: "tops#specific", as: :localized_specific
    get "tools/seo-checker", to: "seo_checkers#show", as: :localized_seo_checker
    post "tools/seo-checker", to: "seo_checkers#create"

    # /en/columns をジャンルキー "en" として解釈させない
    get "columns", to: redirect("/en/ai_article/columns"), as: :localized_columns_root

    # Public article index/show under /en/:genre/columns (must stay inside /en scope)
    scope ":genre/columns", constraints: { genre: /(?!en$)[a-z0-9_]+/ } do
      get "/", to: "columns#index", as: :localized_columns_index
      get "/:id", to: "columns#show", as: :localized_columns_show
    end

    devise_scope :client do
      get "clients/sign_in", to: "clients/sessions#new", as: :new_client_session_en
      post "clients/sign_in", to: "clients/sessions#create", as: :client_session_en
      delete "clients/sign_out", to: "clients/sessions#destroy", as: :destroy_client_session_en
      get "clients/sign_up", to: "clients/registrations#new", as: :new_client_registration_en
      post "clients", to: "clients/registrations#create", as: :client_registration_en
      get "clients/password/new", to: "clients/passwords#new", as: :new_client_password_en
      get "clients/password/edit", to: "clients/passwords#edit", as: :edit_client_password_en
      post "clients/password", to: "clients/passwords#create", as: :client_password_en
      put "clients/password", to: "clients/passwords#update"
      patch "clients/password", to: "clients/passwords#update"
    end
  end

  # --- 1. 最優先：公開用マルチドメイン対応ルート ---
  # カスタムサービスジャンル（DB登録）も許可するため、起動時の固定キー一覧ではなくキー形式で制約する。
  # 実在・アクセス可否の判定はコントローラ側（accessible_public_genre? 等）で行う。
  scope ':genre/columns', constraints: { genre: /(?!en$)[a-z0-9_]+/ } do
    get 'sitemap.xml', to: 'column_sitemaps#show', as: :genre_columns_sitemap, defaults: { format: :xml }
    get '/',    to: 'columns#index', as: :columns_index
    get '/:id', to: 'columns#show',  as: :columns_show
  end

  # --- 2. 管理機能・共通ルート ---
  post 'columns/generate_from_selected', to: 'columns#generate_from_selected'
  post 'columns/bulk_update_drafts', to: 'columns#bulk_update_drafts'

  resources :columns do
    collection do
      get :draft
      get :check_bulk_image_count
      post :bulk_generate_images
      post :generate_pillar
      post :generate_from_selected
      match 'bulk_update_drafts', via: [:post, :patch]
    end

    member do
      patch :remove_image
      post :generate_title
      post :create_child_title
      patch :approve
      patch :publish
      patch :unpublish
    end
  end

  root to: 'tops#index'

  get "privacy", to: "tops#privacy"
  get "tos", to: "tops#tos"
  get "specific", to: "tops#specific"
  get "/overseas", to: "tops#overseas_seo", as: :overseas_seo
  get "/overseas-seo", to: redirect("/overseas", status: 301)
  get "/development", to: "tops#development", as: :development
  post "/development", to: "tops#create_development_inquiry", as: :development_inquiry

  resources :problems

  get '/tops',    to: 'tops#index'

  get  "/tools/seo-checker", to: "seo_checkers#show", as: :seo_checker
  post "/tools/seo-checker", to: "seo_checkers#create"

  get 'draft/progress', to: 'draft#progress'
  resources :contracts

  get 'checkout/confirmation', to: 'checkout#confirmation', as: :checkout_confirmation
  post 'checkout/create', to: 'checkout#create', as: :checkout_create
  get 'checkout/success', to: 'checkout#success', as: :checkout_success
  get 'checkout/cancel', to: 'checkout#cancel', as: :checkout_cancel

  get 'plans', to: 'plans#index', as: :plans
  post 'plans/select', to: 'plans#select', as: :select_plan

  get '/unsubscribe/:token', to: 'unsubscribes#show', as: :unsubscribe
  post '/webhooks/stripe', to: 'webhooks#stripe'
  get '/l/:token', to: 'click_tracking#redirect', as: :click_tracking

  # API for article distribution
  namespace :api do
    namespace :v1 do
      resources :articles, only: [:index] do
        collection do
          post :render_html
        end
      end
      get 'articles/:code', to: 'articles#show', as: :article
    end
  end
end