class RegistrationRequest < ApplicationRecord
  PENDING_STATUS = "pending".freeze
  APPROVED_STATUS = "approved".freeze
  REJECTED_STATUS = "rejected".freeze
  STATUSES = [ PENDING_STATUS, APPROVED_STATUS, REJECTED_STATUS ].freeze

  normalizes :email, with: ->(email) { email.strip.downcase }

  has_secure_password

  belongs_to :reviewed_by_admin, class_name: "User", optional: true

  validates :name, :email, :department, :role, :status, presence: true
  validates :email, format: { with: User::EMAIL_FORMAT }, uniqueness: { case_sensitive: false }
  validates :password, length: { minimum: User::MINIMUM_PASSWORD_LENGTH }, allow_nil: true
  validates :role, inclusion: { in: [ User::EXAM_CELL_COORDINATOR_ROLE ] }
  validates :status, inclusion: { in: STATUSES }
  validate :email_not_already_registered

  scope :pending_first, -> { order(created_at: :asc) }
  scope :recent_first, -> { order(created_at: :desc) }

  def pending?
    status == PENDING_STATUS
  end

  def approve!(admin:)
    transaction do
      update!(
        status: APPROVED_STATUS,
        reviewed_at: Time.current,
        reviewed_by_admin: admin
      )
      create_user_from_request!
    end
  end

  def reject!(admin:)
    update!(
      status: REJECTED_STATUS,
      reviewed_at: Time.current,
      reviewed_by_admin: admin
    )
  end

  private

  def create_user_from_request!
    User.create!(
      name: name,
      email: email,
      department: department,
      role: role,
      password_digest: password_digest
    )
  end

  def email_not_already_registered
    return if email.blank? || !pending?

    errors.add(:email, "has already been taken") if User.where("lower(email) = ?", email.downcase).exists?
  end
end
