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

  # Rails.application.key_generator は起動時の SECRET_KEY_BASE で固定されるため、
  # rake で .env を後から読み込んだ場合にも同じ鍵になるよう、その時点の値から作る（作り方は key_generator と同じ）
  def self.encryptor
    generator = ActiveSupport::KeyGenerator.new(Rails.application.secret_key_base, iterations: 1000)
    key = generator.generate_key("search_console_connection", ActiveSupport::MessageEncryptor.key_len)
    ActiveSupport::MessageEncryptor.new(key)
  end
end
