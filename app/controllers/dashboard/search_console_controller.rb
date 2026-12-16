# Search Console連携（管理者のみ）。全サイトを持つGoogleアカウントで1回許可すると、毎日深夜0時に全サイトの実績を取り込む
class Dashboard::SearchConsoleController < ApplicationController
  before_action :authenticate_admin_or_client!
  before_action :require_admin!
  layout "admin"

  def show
    @connection = SearchConsoleConnection.current
    @status = SearchConsoleImporter.status
    @oauth_ready = SearchConsoleClient.oauth_ready?
    @redirect_uri = callback_uri
    @site_counts = SearchConsoleMetric.group(:site).count
  end

  def connect
    unless SearchConsoleClient.oauth_ready?
      redirect_to dashboard_search_console_path, alert: t("drafity.dashboard.search_console.oauth_missing")
      return
    end
    state = SecureRandom.hex(24)
    session[:search_console_oauth_state] = state
    redirect_to SearchConsoleClient.authorize_url(redirect_uri: callback_uri, state: state)
  end

  def callback
    expected = session.delete(:search_console_oauth_state)
    if params[:error].present?
      redirect_to dashboard_search_console_path, alert: t("drafity.dashboard.search_console.denied")
      return
    end
    if expected.blank? || !ActiveSupport::SecurityUtils.secure_compare(expected, params[:state].to_s)
      redirect_to dashboard_search_console_path, alert: t("drafity.dashboard.search_console.state_mismatch")
      return
    end

    result = SearchConsoleClient.exchange_code(code: params[:code].to_s, redirect_uri: callback_uri)
    SearchConsoleConnection.connect!(email: result[:email], refresh_token: result[:refresh_token])
    spawn_import!
    redirect_to dashboard_search_console_path, notice: t("drafity.dashboard.search_console.connected")
  rescue SearchConsoleClient::Error => e
    redirect_to dashboard_search_console_path, alert: e.message
  end

  def import
    if SearchConsoleConnection.current.nil?
      redirect_to dashboard_search_console_path, alert: t("drafity.dashboard.search_console.not_connected")
      return
    end
    spawn_import!
    redirect_to dashboard_search_console_path, notice: t("drafity.dashboard.search_console.import_started")
  end

  def destroy
    SearchConsoleConnection.delete_all
    redirect_to dashboard_search_console_path, notice: t("drafity.dashboard.search_console.disconnected")
  end

  private

  def require_admin!
    return if acting_as_admin?

    redirect_to dashboard_root_path
  end

  def callback_uri
    dashboard_search_console_callback_url(host: request.host, protocol: request.protocol)
  end

  # 取り込みは数分かかることがあるため、画面を待たせずに裏で行う
  def spawn_import!
    Thread.new do
      Rails.application.executor.wrap do
        ActiveRecord::Base.connection_pool.with_connection do
          SearchConsoleImporter.import!
          ColumnKeywordSelector.assign_all!(Column.where.not(status: "draft"))
        rescue StandardError => e
          Rails.logger.error("[SearchConsole] import failed #{e.class}: #{e.message}")
        end
      end
    end
  end
end
