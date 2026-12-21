class ImportExternalRequestsJob < ApplicationJob
  queue_as :default

  def perform
    result = ExternalRequests::Importer.new.call
    Rails.logger.info(
      "[ImportExternalRequestsJob] created=#{result.created} skipped=#{result.skipped} errors=#{result.errors.size}"
    )
    result.errors.each { |err| Rails.logger.warn("[ImportExternalRequestsJob] #{err}") }
    result
  end
end
