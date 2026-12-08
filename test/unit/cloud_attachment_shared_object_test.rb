# frozen_string_literal: true

require File.expand_path('../../test_helper', __FILE__)

# Copies (Attachment#copy) and deduplicated uploads share disk_filename and
# disk_directory with the row that uploaded the object, but get a later created_on.
class CloudAttachmentSharedObjectTest < ActiveSupport::TestCase
  fixtures :projects, :users, :attachments

  CONFIG = {
    'bucket' => 'redmine-attachments',
    'region' => 'us-east-1',
    'path' => 'ipms/files',
    'access_key_id' => 'minioadmin',
    'secret_access_key' => 'minioadmin',
    'endpoint' => 'http://demo-minio:9000',
    'public_endpoint' => 'http://localhost:9000',
    'force_path_style' => true
  }.freeze

  def setup
    User.current = nil
  end

  # ---------------------------------------------------------------- object key

  def test_key_uses_disk_directory_for_a_row_created_in_a_later_month
    copy = stubbed(Attachment.new(filename: 'a.png', disk_filename: 's3_abc_a.png',
                                  disk_directory: '2026/08', created_on: Time.utc(2026, 10, 26, 7, 33)))

    assert_equal 'ipms/files/2026/08/abc_a.png', copy.send(:cloud_key)
  end

  def test_key_falls_back_to_created_on_without_disk_directory
    row = stubbed(Attachment.new(filename: 'a.png', disk_filename: 's3_abc_a.png',
                                 disk_directory: nil, created_on: Time.utc(2026, 9, 24, 12)))

    assert_equal 'ipms/files/2026/09/abc_a.png', row.send(:cloud_key)
  end

  def test_key_ignores_a_malformed_disk_directory
    row = stubbed(Attachment.new(filename: 'a.png', disk_filename: 's3_abc_a.png',
                                 disk_directory: '../2026', created_on: Time.utc(2026, 9, 24, 12)))

    assert_equal 'ipms/files/2026/09/abc_a.png', row.send(:cloud_key)
  end

  def test_upload_key_follows_disk_directory_and_matches_the_download_key
    # files_to_final_location sets disk_directory (local time) before the upload; at
    # 00:30 +07 on the 1st, created_on/Time.current in UTC is still the previous month.
    row = stubbed(Attachment.new(filename: 'a.png', disk_filename: 'abc_a.png',
                                 disk_directory: '2026/12', created_on: nil))
    upload_key = row.send(:build_upload_key)
    assert_equal 'ipms/files/2026/12/abc_a.png', upload_key

    # storage_backend is memoized with defined?, so the ivar must go, not become nil.
    row.remove_instance_variable(:@storage_backend) if row.instance_variable_defined?(:@storage_backend)
    row.disk_filename = "s3_#{File.basename(upload_key)}"
    row.created_on = Time.utc(2026, 11, 30, 17, 30)
    assert_equal upload_key, row.send(:cloud_key)
  end

  # ---------------------------------------------------------------- delete

  def test_destroying_a_copy_keeps_the_shared_object
    original = cloud_row('2026/08', Time.utc(2026, 8, 12, 2, 10))
    copy = cloud_row('2026/08', Time.utc(2026, 10, 26, 7, 33), original.disk_filename)

    deleted = destroy_recording(copy)

    assert_empty deleted
    assert Attachment.exists?(original.id)
  end

  def test_destroying_the_last_row_deletes_the_object_under_disk_directory
    original = cloud_row('2026/08', Time.utc(2026, 8, 12, 2, 10))
    copy = cloud_row('2026/08', Time.utc(2026, 10, 26, 7, 33), original.disk_filename)

    assert_empty destroy_recording(original)
    assert_equal ["ipms/files/2026/08/#{original.disk_filename.delete_prefix('s3_')}"],
                 destroy_recording(copy)
  end

  def test_rolled_back_destroy_keeps_the_object
    row = cloud_row('2026/08', Time.utc(2026, 8, 12, 2, 10))
    row = stubbed(Attachment.find(row.id))
    deleted = record_deletes(row)

    Attachment.transaction(requires_new: true) do
      row.destroy
      raise ActiveRecord::Rollback
    end

    assert_empty deleted
    assert Attachment.exists?(row.id)
  end

  def test_core_delete_from_disk_does_not_download_a_cloud_object
    row = stubbed(Attachment.new(filename: 'a.png', disk_filename: 's3_abc_a.png',
                                 disk_directory: '2026/08', digest: 'f' * 64, filesize: 10))
    row.define_singleton_method(:diskfile) { raise 'must not download the object' }

    row.send(:delete_from_disk!)
  end

  private

  def stubbed(attachment)
    attachment.define_singleton_method(:cloud_config) { CONFIG }
    attachment
  end

  # A saved row with a cloud disk_filename. Saved as a local name first so create
  # callbacks never touch storage, then switched without callbacks.
  def cloud_row(disk_directory, created_on, disk_filename = nil)
    disk_filename ||= "s3_#{SecureRandom.hex(16)}_20260812-091018-014.png"
    row = Attachment.new(filename: 'shared.png', content_type: 'image/png', filesize: 10,
                         digest: SecureRandom.hex(32), author: User.find(2))
    row.save!
    row.update_columns(disk_filename: disk_filename, disk_directory: disk_directory,
                       created_on: created_on)
    row
  end

  def record_deletes(row)
    deleted = []
    row.define_singleton_method(:delete_from_backend) { |key| deleted << key }
    deleted
  end

  def destroy_recording(row)
    row = stubbed(Attachment.find(row.id))
    deleted = record_deletes(row)
    row.destroy
    deleted
  end
end
