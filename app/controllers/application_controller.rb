class ApplicationController < ActionController::Base
  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # Changes to the importmap will invalidate the etag for HTML responses
  stale_when_importmap_changes

  helper_method :current_user, :user_signed_in?

  private

  def current_user
    @current_user ||= User.find_by(id: session[:user_id]) if session[:user_id]
  end

  def user_signed_in?
    current_user.present?
  end

  def authenticate_user!
    return if user_signed_in?

    reset_session if session[:user_id].present?
    redirect_to pages_login_path, alert: "Please log in with a registered account."
  end

  def redirect_if_authenticated
    redirect_to pages_dashboard_path if user_signed_in?
  end

  def require_admin!
    return if current_user&.admin?

    redirect_to pages_dashboard_path, alert: "Admin access only."
  end

  def require_exam_cell_or_admin!
    return if current_user&.admin? || current_user&.exam_cell_coordinator?

    redirect_to pages_dashboard_path, alert: "Exam cell access only."
  end

  def require_faculty_workflow!
    return if current_user&.faculty?

    redirect_to pages_dashboard_path, alert: "This section is only available to faculty accounts."
  end

  def require_question_bank_manager!
    return if current_user&.admin? || current_user&.faculty?

    redirect_to pages_dashboard_path, alert: "Only faculty and admin can manage the question bank."
  end
end
