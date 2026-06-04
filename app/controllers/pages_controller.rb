require 'csv'
require 'rexml/document'
require 'securerandom'
require 'zip'

class PagesController < ApplicationController
  before_action :authenticate_user!, except: [ :login, :register ]
  before_action :redirect_if_authenticated, only: [ :login, :register ]
  before_action :require_faculty_workflow!, only: [
    :manage_subjects, :add_subject, :add_question, :import_questions_page,
    :create_paper, :import_questions, :edit_subject, :update_subject, :edit_question,
    :update_question, :generate_paper
  ]
  before_action :require_question_bank_access!, only: [ :question_bank ]
  before_action :require_question_bank_manager!, only: [ :delete_question, :delete_import_batch ]
  before_action :require_admin!, only: [ :edit_user, :update_user, :delete_user, :approve_registration_request, :reject_registration_request ]

  def login; end
  def register; end

  def dashboard
    if current_user.admin?
      load_admin_dashboard
      render :admin_dashboard
      return
    end

    if current_user.exam_cell_coordinator?
      load_exam_cell_dashboard
      render :exam_cell_dashboard
      return
    end

    @total_papers = current_user.exam_papers.count
    @total_questions = current_user.question_banks.count
    @total_subjects = current_user.subjects.count
    @recent_papers = current_user.exam_papers.includes(:subject).order(created_at: :desc).limit(5)
  end

  def question_bank
    @subjects = accessible_subjects.order(name: :asc)
    @typed_questions = accessible_questions.typed_entries.includes(:subject, :user).order(created_at: :desc)
    @imported_batches = grouped_import_batches
  end

  def manage_subjects
    @subjects = current_user.subjects.order(code: :asc)
  end

  def add_subject
    @subject = current_user.subjects.new(
      name: params[:name],
      code: params[:code],
      department: params[:department],
      semester: params[:semester]
    )

    if @subject.save
      redirect_to pages_manage_subjects_path, notice: "Subject created!"
    else
      redirect_to pages_manage_subjects_path, alert: @subject.errors.full_messages.to_sentence
    end
  end

  def add_question
    subject = current_user.subjects.find(params[:subject_id])
    section = Question.resolve_section(marks: params[:marks], difficulty: params[:difficulty])
    attributes = Question.attributes_for_section(section)

    @question = current_user.question_banks.new(
      content: params[:content],
      difficulty: attributes[:difficulty] || params[:difficulty],
      marks: attributes[:marks] || params[:marks],
      subject: subject,
      unit: params[:unit],
      entry_mode: "typed"
    )
    
    if @question.save
      redirect_to pages_question_bank_path, notice: "Question saved!"
    else
      redirect_to pages_question_bank_path, alert: "Error: #{@question.errors.full_messages.join(', ')}"
    end
  end

  def import_questions_page
    @subjects = current_user.subjects.order(name: :asc)
  end

  def delete_paper
    @paper = manageable_papers.find(params[:id])
    @paper.destroy
    redirect_to pages_generated_papers_path, notice: "Paper deleted successfully."
  end

  def create_paper
    @subject = current_user.subjects.find(params[:subject_id])
    selected_units = requested_units
    generator_mode = requested_generator_mode
    available_questions = filtered_questions_for_paper(@subject, selected_units)
    requested_total_marks = params[:total_marks].to_i
    section_counts = requested_section_counts
    manual_section_counts = requested_manual_section_counts(selected_units)

    generated_total_marks =
      if manual_randomizer_mode?
        calculate_manual_total_marks(manual_section_counts)
      else
        calculate_total_marks(section_counts)
      end

    shortages =
      if manual_randomizer_mode?
        unavailable_manual_sections(available_questions, manual_section_counts)
      else
        unavailable_sections(available_questions, section_counts)
      end

    selected_questions = select_questions_for_paper(
      available_questions,
      section_counts: section_counts,
      manual_section_counts: manual_section_counts,
      generator_mode: generator_mode
    )

    requested_question_total =
      if manual_randomizer_mode?
        manual_question_count(manual_section_counts)
      else
        section_counts.values.sum
      end

    if requested_question_total <= 0
      redirect_to_generate_paper(alert: "Enter at least one question count before generating the paper.")
      return
    end

    if unit_filter_requested? && selected_units.empty?
      redirect_to_generate_paper(alert: "Select at least one unit before generating the paper.")
      return
    end

    if requested_total_marks <= 0
      redirect_to_generate_paper(alert: "Enter a valid total marks value.")
      return
    end

    if generated_total_marks != requested_total_marks
      redirect_to_generate_paper(alert: "Total marks mismatch. The selected questions add up to #{generated_total_marks} marks.")
      return
    end

    if shortages.any?
      redirect_to_generate_paper(alert: shortages.join(", "))
      return
    end

    if selected_questions.values.flatten.size != requested_question_total
      redirect_to_generate_paper(alert: "Unable to build a paper from the available question bank for the selected units.")
      return
    end

    @paper = current_user.exam_papers.new(
      title: params[:title],
      exam_type: params[:exam_type],
      subject: @subject,
      total_marks: requested_total_marks,
      duration: params[:duration],
      instructions: params[:instructions]
    )

    if @paper.save
      ActiveRecord::Base.transaction do
        selected_questions.each_value do |questions|
          questions.each do |question|
            PaperQuestion.create!(paper: @paper, question: question)
          end
        end
      end

      redirect_to view_paper_path(id: @paper.id)
    else
      redirect_to_generate_paper(alert: "Failed to generate paper.")
    end
  end

  def import_questions
    file = params[:file]
    subject = current_user.subjects.find(params[:subject_id])

    if file.present?
      begin
        import_batch_id = SecureRandom.uuid
        import_source_name = file.original_filename.to_s

        ActiveRecord::Base.transaction do
          import_rows(file).each do |row|
            create_imported_question!(
              row,
              subject,
              import_batch_id: import_batch_id,
              import_source_name: import_source_name
            )
          end
        end

        redirect_to pages_question_bank_path, notice: "Questions imported successfully!"
      rescue CSV::MalformedCSVError, ArgumentError, ActiveRecord::RecordInvalid => e
        redirect_to pages_question_bank_path, alert: "Import error: #{e.message}"
      end
    else
      redirect_to pages_question_bank_path, alert: "Please upload a valid CSV or DOCX file."
    end
  end

  def edit_subject
    @subject = current_user.subjects.find(params[:id])
  end

  def update_subject
    @subject = current_user.subjects.find(params[:id])
    if @subject.update(name: params[:name], code: params[:code], department: params[:department], semester: params[:semester])
      redirect_to pages_manage_subjects_path, notice: "Subject updated successfully!"
    else
      render :edit_subject, alert: "Failed to update subject."
    end
  end

  def edit_question
    @question = current_user.question_banks.find(params[:id])
    @subjects = current_user.subjects.order(name: :asc)
  end

  def update_question
    @question = current_user.question_banks.find(params[:id])
    subject = current_user.subjects.find(params[:subject_id])
    section = Question.resolve_section(marks: params[:marks], difficulty: params[:difficulty])
    attributes = Question.attributes_for_section(section)

    if @question.update(
      content: params[:content],
      marks: attributes[:marks] || params[:marks],
      difficulty: attributes[:difficulty] || params[:difficulty],
      unit: params[:unit],
      subject: subject
    )
      redirect_to pages_question_bank_path, notice: "Question updated successfully!"
    else
      redirect_to edit_question_path(@question), alert: "Failed to update question."
    end
  end

  def delete_question
    @question = manageable_questions.find(params[:id])
    @question.destroy
    redirect_to pages_question_bank_path, notice: "Question deleted successfully."
  end

  def delete_import_batch
    batch_questions = imported_questions_for_group(params[:group_key] || params[:batch_id])

    if batch_questions.exists?
      file_name = batch_questions.first.import_source_label
      batch_questions.destroy_all
      redirect_to pages_question_bank_path, notice: "#{file_name} deleted successfully."
    else
      redirect_to pages_question_bank_path, alert: "Imported file not found."
    end
  end

  def approve_registration_request
    request = pending_registration_requests.find(params[:id])
    request.approve!(admin: current_user)
    redirect_to pages_dashboard_path, notice: "Exam cell coordinator account approved and created."
  rescue ActiveRecord::RecordInvalid => e
    redirect_to pages_dashboard_path, alert: e.record.errors.full_messages.to_sentence
  end

  def reject_registration_request
    request = pending_registration_requests.find(params[:id])
    request.reject!(admin: current_user)
    redirect_to pages_dashboard_path, notice: "Exam cell coordinator request rejected."
  end

  def generate_paper
    @form_state = default_generate_paper_form.merge(flash[:generate_paper_form] || {})
    @selected_units = Array(@form_state["units"]).map(&:to_s)
    @subjects = current_user.subjects.order(name: :asc)
  end

  def generated_papers
    @papers = accessible_papers.includes(:subject, :user).order(created_at: :desc)
  end

  def view_paper
    @paper = accessible_papers.find(params[:id])
    questions = @paper.questions.to_a
    @section_a_questions = questions.select { |question| question.section_name == "A" }
    @section_b_questions = questions.select { |question| question.section_name == "B" }
    @section_c_questions = questions.select { |question| question.section_name == "C" }
  end

  def edit_user
    @user = manageable_users.find(params[:id])
  end

  def update_user
    @user = manageable_users.find(params[:id])

    if @user.update(admin_user_params)
      redirect_to pages_dashboard_path, notice: "User updated successfully."
    else
      flash.now[:alert] = @user.errors.full_messages.to_sentence
      render :edit_user, status: :unprocessable_entity
    end
  end

  def delete_user
    @user = manageable_users.find(params[:id])
    @user.destroy
    redirect_to pages_dashboard_path, notice: "User deleted successfully."
  end

  private

  def redirect_if_authenticated
    redirect_to pages_dashboard_path if user_signed_in?
  end

  def requested_section_counts
    {
      "A" => params[:section_a_count].to_i,
      "B" => params[:section_b_count].to_i,
      "C" => params[:section_c_count].to_i
    }
  end

  def calculate_total_marks(section_counts)
    section_counts.sum do |section, count|
      count * Question::SECTION_RULES.fetch(section)[:marks]
    end
  end

  def calculate_manual_total_marks(manual_section_counts)
    manual_section_counts.values.sum { |section_counts| calculate_total_marks(section_counts) }
  end

  def unavailable_sections(questions, section_counts)
    available_counts = questions.group_by(&:marks).transform_values(&:count)

    section_counts.filter_map do |section, count|
      next if count <= 0

      marks = Question::SECTION_RULES.fetch(section)[:marks]
      available = available_counts.fetch(marks, 0)
      next if available >= count

      "Only #{available} question(s) available for #{marks}-mark section"
    end
  end

  def unavailable_manual_sections(questions, manual_section_counts)
    manual_section_counts.flat_map do |unit, section_counts|
      unit_questions = questions.select do |question|
        normalized_unit_value(question.unit) == unit
      end

      section_counts.filter_map do |section, count|
        next if count <= 0

        available = unit_questions.count { |question| question.section_name == section }
        next if available >= count

        "Only #{available} question(s) available for Unit #{unit} Section #{section}"
      end
    end
  end

  def load_csv_content(file)
    raw_content = file.read
    raw_content.force_encoding(Encoding::BINARY)

    [ "utf-8", "windows-1252", "iso-8859-1" ].each do |encoding|
      converted = raw_content.encode(
        Encoding::UTF_8,
        encoding,
        invalid: :replace,
        undef: :replace,
        replace: ""
      )
      return converted if converted.valid_encoding?
    rescue Encoding::UndefinedConversionError, Encoding::InvalidByteSequenceError
      next
    end

    raw_content.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "")
  end

  def import_rows(file)
    case File.extname(file.original_filename.to_s).downcase
    when ".csv"
      parse_csv_rows(file)
    when ".docx"
      parse_docx_rows(file)
    else
      raise ArgumentError, "Only CSV and DOCX files are supported."
    end
  end

  def parse_csv_rows(file)
    csv_content = load_csv_content(file)

    CSV.parse(csv_content, headers: true).map(&:to_h)
  end

  def parse_docx_rows(file)
    rows = QuestionBankParser.parse(extract_docx_paragraphs(file))
    raise ArgumentError, "No questions were found in the Word file." if rows.empty?

    rows
  end

  def extract_docx_paragraphs(file)
    paragraphs = []

    Zip::File.open_buffer(File.binread(file.tempfile.path)) do |zip_file|
      document_entry = zip_file.find_entry("word/document.xml")
      raise ArgumentError, "The DOCX file is missing document content." unless document_entry

      xml = REXML::Document.new(document_entry.get_input_stream.read)
      REXML::XPath.each(xml, "//w:body/w:p", { "w" => "http://schemas.openxmlformats.org/wordprocessingml/2006/main" }) do |paragraph|
        text_parts = []
        paragraph.elements.each(".//*") do |node|
          case node.name
          when "t"
            text_parts << node.text.to_s
          when "tab"
            text_parts << " "
          when "br", "cr"
            text_parts << " "
          end
        end
        paragraph_text = text_parts.join
        paragraphs << paragraph_text if paragraph_text.present?
      end
    end

    paragraphs
  end

  def select_questions_for_paper(questions, section_counts:, manual_section_counts:, generator_mode:)
    generator = QuestionPaperGenerator.new(
      questions: questions,
      selected_units: requested_units
    )

    if generator_mode == "manual"
      generator.build_manual(manual_section_counts)
    else
      generator.build(section_counts)
    end
  end

  def requested_units
    Array(params[:units])
      .map { |value| normalized_unit_value(value) }
      .select { |unit| available_unit_options.include?(unit) }
      .uniq
  end

  def unit_filter_requested?
    manual_randomizer_mode? || params[:unit_filter_present].present? || params.key?(:units)
  end

  def requested_manual_section_counts(selected_units)
    selected_units.each_with_object({}) do |unit, counts|
      unit_params = params.dig(:manual_section_counts, unit) || params.dig("manual_section_counts", unit) || {}
      counts[unit] = {
        "A" => unit_params["A"].to_i,
        "B" => unit_params["B"].to_i,
        "C" => unit_params["C"].to_i
      }
    end
  end

  def manual_question_count(manual_section_counts)
    manual_section_counts.values.sum { |counts| counts.values.sum }
  end

  def available_unit_options
    %w[1 2 3 4 5]
  end

  def filtered_questions_for_paper(subject, selected_units)
    questions = subject.questions.where(user: current_user).to_a
    return questions if selected_units.empty?

    questions.select do |question|
      selected_units.include?(normalized_unit_value(question.unit))
    end
  end

  def normalized_unit_value(unit)
    Question.normalize_unit_value(unit)
  end

  def requested_generator_mode
    manual_randomizer_mode? ? "manual" : "normal"
  end

  def manual_randomizer_mode?
    params[:generator_mode].to_s == "manual"
  end

  def default_generate_paper_form
    {
      "title" => "Mid-Term Examination 2026",
      "exam_type" => "First Internal",
      "subject_id" => "",
      "duration" => "3 Hours",
      "total_marks" => 44,
      "instructions" => "",
      "generator_mode" => "normal",
      "section_counts" => {
        "A" => 5,
        "B" => 3,
        "C" => 2
      },
      "units" => [],
      "manual_section_counts" => {}
    }
  end

  def current_generate_paper_form_state
    selected_units = requested_units

    {
      "title" => params[:title].presence || default_generate_paper_form["title"],
      "exam_type" => params[:exam_type].presence || default_generate_paper_form["exam_type"],
      "subject_id" => params[:subject_id].to_s,
      "duration" => params[:duration].presence || default_generate_paper_form["duration"],
      "total_marks" => params[:total_marks].presence || default_generate_paper_form["total_marks"],
      "instructions" => params[:instructions].to_s,
      "generator_mode" => requested_generator_mode,
      "section_counts" => requested_section_counts.transform_values(&:to_i),
      "units" => selected_units,
      "manual_section_counts" => requested_manual_section_counts(selected_units)
    }
  end

  def redirect_to_generate_paper(alert:)
    flash[:generate_paper_form] = current_generate_paper_form_state
    redirect_to pages_generate_paper_path, alert: alert
  end

  def grouped_import_batches
    accessible_questions.imported_entries
      .includes(:subject)
      .order(created_at: :desc)
      .group_by { |question| import_group_key_for(question) }
      .map do |group_key, questions|
        first_question = questions.first

        {
          group_key: group_key,
          file_name: import_group_label_for(first_question),
          question_count: questions.size,
          subject_codes: questions.map { |question| question.subject.code }.uniq.sort,
          imported_at: questions.max_by(&:created_at)&.created_at
        }
      end
      .sort_by { |batch| batch[:imported_at] || Time.at(0) }
      .reverse
  end

  def create_imported_question!(row, subject, import_batch_id:, import_source_name:)
    section_attributes = Question.attributes_for_section(row["section"])
    section = Question.resolve_section(
      section: row["section"],
      marks: row["marks"],
      difficulty: row["difficulty"]
    )
    resolved_attributes = Question.attributes_for_section(section)

    current_user.question_banks.create!(
      content: row["content"].presence || row["text"].presence,
      difficulty: resolved_attributes[:difficulty] || section_attributes[:difficulty] || row["difficulty"],
      marks: resolved_attributes[:marks] || section_attributes[:marks] || row["marks"],
      unit: row["unit"],
      subject: subject,
      entry_mode: "imported",
      import_batch_id: import_batch_id,
      import_source_name: import_source_name
    )
  end

  def import_group_key_for(question)
    if question.import_batch_id.present?
      "batch:#{question.import_batch_id}"
    elsif question.import_source_name.present?
      "source:#{question.import_source_name}"
    else
      "legacy:#{question.id}"
    end
  end

  def import_group_label_for(question)
    question.import_source_label
  end

  def imported_questions_for_group(group_key)
    return Question.none if group_key.blank?

    question_scope = manageable_questions.imported_entries

    if group_key.start_with?("batch:")
      question_scope.for_import_batch(group_key.delete_prefix("batch:"))
    elsif group_key.start_with?("source:")
      question_scope.where(import_batch_id: nil, import_source_name: group_key.delete_prefix("source:"))
    elsif group_key.start_with?("legacy:")
      question_scope.where(id: group_key.delete_prefix("legacy:"))
    else
      Question.none
    end
  end

  def accessible_papers
    if current_user.admin? || current_user.exam_cell_coordinator?
      Paper.all
    else
      current_user.exam_papers
    end
  end

  def load_admin_dashboard
    @total_users = User.count
    @total_faculty = User.where.not(role: [ User::ADMIN_ROLE, User::EXAM_CELL_COORDINATOR_ROLE ]).count
    @total_exam_cell = User.where(role: User::EXAM_CELL_COORDINATOR_ROLE).count
    @total_questions = Question.count
    @total_papers = Paper.count
    @users = User.alphabetical
    @pending_registration_requests = pending_registration_requests.includes(:reviewed_by_admin)
    @recent_registration_requests = RegistrationRequest.recent_first.limit(10)
  end

  def load_exam_cell_dashboard
    @total_papers = Paper.count
    @total_questions = Question.count
    @total_faculty = User.where.not(role: [ User::ADMIN_ROLE, User::EXAM_CELL_COORDINATOR_ROLE ]).count
    @recent_papers = Paper.includes(:subject, :user).order(created_at: :desc).limit(10)
  end

  def manageable_users
    User.where.not(id: current_user.id).alphabetical
  end

  def pending_registration_requests
    RegistrationRequest.where(status: RegistrationRequest::PENDING_STATUS).pending_first
  end

  def accessible_subjects
    current_user.admin? || current_user.exam_cell_coordinator? ? Subject.all : current_user.subjects
  end

  def accessible_questions
    current_user.admin? || current_user.exam_cell_coordinator? ? Question.all : current_user.question_banks
  end

  def manageable_questions
    current_user.admin? ? Question.all : current_user.question_banks
  end

  def manageable_papers
    current_user.admin? ? Paper.all : current_user.exam_papers
  end

  def require_question_bank_access!
    return if current_user&.admin? || current_user&.exam_cell_coordinator? || current_user&.faculty?

    redirect_to pages_dashboard_path, alert: "Question bank access only."
  end

  def admin_user_params
    params.require(:user).permit(:name, :email, :department, :role, :password, :password_confirmation)
  end
end
