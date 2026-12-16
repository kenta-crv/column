# 「Googleと連携」で許可したGoogleアカウント。Search Consoleの全サイトをこのアカウントの権限で読む（1件だけ持つ）
# リフレッシュトークンは暗号化して保存する
class SearchConsoleConnection < ApplicationRecord
  def self.current
    order(updated_at: :desc).first
  end

  def self.connect!(email:, refresh_token:)
    transaction do
      delete_all
      create!(email: email, refresh_token: refresh_token, connected_at: Time.current)
    end
  end

  def refresh_token
    self.class.encryptor.decrypt_and_verify(refresh_token_ciphertext.to_s)
  rescue ActiveSupport::MessageVerifier::InvalidSignature, ActiveSupport::MessageEncryptor::InvalidMessage
    nil
  end

  def refresh_token=(value)
    self.refresh_token_ciphertext = self.class.encryptor.encrypt_and_sign(value.to_s)
  end

  def self.encryptor
    key = Rails.application.key_generator.generate_key("search_console_connection", ActiveSupport::MessageEncryptor.key_len)
    ActiveSupport::MessageEncryptor.new(key)
  end
end
