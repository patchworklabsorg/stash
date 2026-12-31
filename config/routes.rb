Rails.application.routes.draw do
  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # "/" sends you to sign-in, or to the archive list when you are signed in.
  root "home#show"

  get "sign_in" => "sessions#new"
  post "auth/weave" => "sessions#create", as: :auth_weave
  get "auth/callback" => "sessions#callback"
  delete "sign_out" => "sessions#destroy"

  # The dev-only sign-in. These routes exist only in development and test. The app refuses to
  # boot in production and staging with STASH_AUTH_MODE=dev. Outside dev mode the controller
  # answers 404.
  if Rails.env.local?
    get "dev/sign_in" => "dev_sessions#new"
    post "dev/sign_in" => "dev_sessions#create"
  end

  # Archives by public id (arc_...). Archive#to_param gives the public id.
  resources :archives, only: %i[index show new create destroy] do
    post :rerun, on: :member
    # The branches and tags that moved since the archive of the URL before it. The timeline loads it.
    get :refs, on: :member
    # Two archives of one URL side by side: /archives/<id>/compare?with=<id>.
    get :compare, on: :member
    # Every archive of one URL in time order, with its follows: /archives/timeline?url=...
    get :timeline, on: :collection
  end

  # The bookmarklet that opens the archive form: /archives/new?url=...
  get "help" => "help#show"

  # Every archive and follow of one project of one app: /projects?app=<client_id>&project=<id>.
  # The ids are the app's own, so the route holds no id of Stash.
  get "projects" => "projects#show", as: :project

  # Follows that an archivist starts and stops on the timeline page (Follow).
  resources :follows, only: %i[create destroy]

  # One artifact's file, by public id (art_...), through a signed storage URL.
  resources :artifacts, only: :show do
    # The viewer for a `view` artifact: the page around the frame, and the frame's document.
    get :view, on: :member
    get :frame, on: :member
  end

  # The files of an archived repository, by the git capture's public id (cap_...). The path of a
  # file or a directory is a query parameter: it comes from the repository and can hold anything.
  scope "captures/:capture_id", controller: "repository_files", as: "capture" do
    get "files", action: :index
    get "file", action: :show
    get "file/raw", action: :raw, as: :raw_file
    get "readme", action: :readme
  end

  # The archive API for patch apps, such as Krater. Bearer tokens from Weave, no session.
  namespace :api do
    namespace :v1 do
      resources :archives, only: %i[index show create]
      # Archive a URL again and again until the follow ends (Follow).
      resources :follows, only: %i[index show create destroy]
      # The results that a patch app keeps of a project, for staff only. The id is the app's own.
      resources :results, only: %i[update destroy], param: :project, constraints: { project: %r{[^/]+} }, format: false
      # Whether Stash can read a GitHub repository, before a patch app takes its URL.
      get "access", to: "access#show"
    end
  end

  # The results that patch apps keep of completed projects (ResultRecord), for admins.
  resources :results, only: %i[index show]

  # Storage, failures, stuck work, follows and the setup checks (StatusReport), for admins.
  get "admin" => "status_reports#show", as: :status_report
  # Who deleted, ran again or stopped what, and why (AuditEvent), for admins. Read-only.
  get "admin/audit" => "audit_events#index", as: :audit_events
  # What Stash told the patch apps, and whether it arrived (Events), for admins.
  get "admin/events" => "event_deliveries#index", as: :event_deliveries

  # The GoodJob dashboard, for admins. The constraint reads the session cookie.
  mount GoodJob::Engine => "admin/jobs", constraints: AdminConstraint.new
end
