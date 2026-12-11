class ContractMailer < ActionMailer::Base
  default from: "info@j-work.jp"
  layout "mailer"

  def received_email(contract)
    @contract = contract
    @inquiry_rows = inquiry_rows_for(contract)
    # From を問い合わせ者アドレスに差し替えると、SMTP受理後に届かないことがある。
    # 認証済みの自社アドレスを From にし、返信先だけ問い合わせ者にする。
    mail(
      from: "info@j-work.jp",
      reply_to: @contract.email,
      to: "info@j-work.jp",
      subject: "【Drafity受託開発】お問い合わせがありました"
    )
  end

  def send_email(contract)
    @contract = contract
    @inquiry_rows = inquiry_rows_for(contract)
    mail(
      from: "info@j-work.jp",
      to: @contract.email,
      subject: "【Drafity受託開発】お問い合わせを受け付けました"
    )
  end

  private

  def inquiry_rows_for(contract)
    parsed = parse_development_message(contract.message.to_s)
    [
      ["会社名", contract.company],
      ["担当者名", contract.name],
      ["電話番号", contract.tel],
      ["メールアドレス", contract.email],
      ["作りたいシステム", parsed[:system_type].presence || contract.service],
      ["主な利用者", parsed[:audience]],
      ["今の状態", parsed[:situation]],
      ["開発してほしい内容", parsed[:body].presence || contract.message]
    ].reject { |_label, value| value.to_s.strip.empty? }
  end

  def parse_development_message(message)
    system_type = message[/作りたいシステム:\s*(.+)/, 1]
    audience = message[/主な利用者:\s*(.+)/, 1]
    situation = message[/今の状態:\s*(.+)/, 1]
    body = message.sub(/\A作りたいシステム:.*\n主な利用者:.*\n今の状態:.*\n*/m, "").strip
    {
      system_type: system_type.to_s.strip,
      audience: audience.to_s.strip,
      situation: situation.to_s.strip,
      body: body
    }
  end
end
