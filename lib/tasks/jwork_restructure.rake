# frozen_string_literal: true

# J Work（j-work.jp / 外国人ジャンル cargo）の記事整理を1回で実行する（2026-12-22）。
#   DRY_RUN=1 RAILS_ENV=production bin/rails jwork:restructure   … 変更せず予定だけ表示
#   RAILS_ENV=production nohup bin/rails jwork:restructure > log/jwork_restructure.log 2>&1 &
#   SKIP_GENERATE=1 … 整理だけ行い、新規作成・書き直しはしない
# 済んだ作業は飛ばすので、途中で止まっても再実行できる（書き直しは REWRITE_FROM=slug で途中から再開）。
# 日本語の求職者向けAmazonドライバー記事17本と、ひらがな記事30本は触らない（2026-12-22 決定）。
# 「未払い賃金の相談窓口一覧」「在留資格認定証明書」はクリック実績があるため書き直さない。
namespace :jwork do
  desc "J Work記事の整理（企業向け：非公開193本・書き直し89本・新規3本）"
  task restructure: :environment do
    EnvFile.load!
    dry = ENV["DRY_RUN"].present?
    genre_key = "cargo"
    log = ->(msg) { puts "[jwork] #{msg}" }
    find = ->(slug) { Column.find_by_param(slug) }

    merge = {
      "foreign-driver-guide-2026" => %w[
      shipper-light-cargo-outsourcing-comparison-guide
      haisou-jiko-sekinin
      reitou-reizou-haisou-last-mile
      fuzai-saida-tasu-okiha-rokka-katsuyo
      btob-light-cargo-delivery-case-studies
      keikabutsu-contract-tips
      jisha-haitatsu-ittaku-ikou
      light-cargo-service-pricing
      light-cargo-delivery-case-studies
      jisha-haihi-simulation
      light-cargo-commission-price-guide
      light-cargo-delivery-2
      medical-delivery-light-cargo
      in-house-delivery-vs-light-cargo-outsourcing
      light-cargo-delivery
      construction-light-cargo-success
      light-cargo-partner-performance-indicators
      first-step-logistics-dx
      spot-vs-regular-contract-cost-comparison
      accident-company-liability-delivery-driver
      spot-delivery-utilization
      delivery-speed-improvement
      small-large-delivery
      ec-light-cargo-delivery-optimization
      delivery-cargo-complete
      haisou-route-saiten
      light-cargo-delivery-guide
      why-delivery-troubles-are-few
      types-of-light-cargo-carriers-and-contract-forms
      last-mile-strategy
    ],
      "registered-support-org-vs-kanri-shien" => %w[
      foreign-support-organizations-role-and-how-to-find-them
      basics-of-role-of-foreign-national-support-organizations
      how-to-use-events-for-foreign-support-organizations-and-benefits-of-attendance
      foreign-support-success-cases
      role-of-foreign-resident-support-organizations
      foreign-support-organizations-events-and-participation
      steps-to-use-consultation-window-for-foreign-support-organizations
      risks-and-cautions-when-using-foreign-support-organizations
      foreign-national-support-organization-collaboration-benefits
      collaborating-with-foreign-support-organizations-successfully
      cost-using-foreign-support-organizations
      reasons-need-foreign-resident-support-organization-services
      role-and-social-significance-of-foreign-support-organizations
      future-and-trends-of-foreign-resident-support-organizations
      how-to-utilize-systems-and-mechanisms-of-foreign-resident-support-organizations
      how-to-choose-foreign-support-organizations
      types-and-features-of-consultation-services-provided-by-foreign-support-organiza
      benefits-of-using-consultation-services-by-foreign-resident-support-organization
      approach-to-utilize-foreign-support-organizations
    ],
      "foreign-employment-onboarding" => %w[
      post-arrival-japan-procedures-residence-registration-my-number-insurance-bank-ac
      resident-registration-after-arrival-japan
      resident-registration-required-documents-foreign-nationals
      residence-registration-regional-guide
      japan-health-insurance-system-steps-foreigners
      my-number-acquisition-steps-for-foreign-nationals
      bank-account-opening-required-documents-and-procedure-for-foreign-nationals
      japan-resident-registration-procedures-after-arrival-documents
      mynumber-operations-management-foreign-nationals
      financial-institutions-account-opening-criteria-foreigners
      risks-and-cautions-when-registering-residency
      my-number-resident-registration-relationship-foreigners
      bank-account-opening-tips-for-foreign-nationals
      future-trends-of-my-number-system-foreign-residents
      health-insurance-system-coverage-enrollment-process-foreigners
      benefits-and-drawbacks-of-health-insurance-enrollment
      cost-effectiveness-of-insurance-for-foreign-nationals
      my-number-acquisition-background-for-foreign-nationals
      japan-national-health-insurance-system
      steps-for-building-foreign-worker-acceptance-systems
      communication-strategy-for-successful-foreign-employee-employment
      cultural-understanding-in-foreign-employee-employment
      foreigner-employment-acceptance-system-examples
      steps-to-develop-acceptance-system-for-foreign-workers
    ],
      "foreign-worker-labor-dispute-consultation-public-agencies" => %w[
      foreign-worker-labor-trouble-consultation-guide
      public-consultation-for-foreign-workers
      foreign-worker-labor-dispute-faq
      labor-dispute-resolution-procedure-for-foreign-workers
      public-support-systems-for-foreign-workers-how-to-use
      foreign-worker-risks-and-precautions
    ],
      "foreign-worker-unpaid-wages-consultation-hotlines" => %w[
      foreign-worker-unpaid-wages-causes-and-background
      unpaid-wages-consultation-foreign-workers
      how-foreign-workers-claim-unpaid-wages
      foreign-worker-unpaid-wages-steps
      unpaid-wages-success-and-failure-cases-for-foreign-workers
      unpaid-wages-foreign-workers-future-trends
    ],
      "foreign-worker-harassment-actions" => %w[
      how-to-choose-harassment-prevention-measures-for-foreign-workers
      foreign-worker-harassment-laws
      harassment-measures-for-foreign-workers
      harassment-consultation-cases-foreign-workers
    ],
      "amazon-delivery-cargo" => %w[
      amazon-delivery-cargo-2
      amazon-guide-delivery-cargo
    ],
      "amazon-dsp-driver-cargo" => %w[
      amazon-delivery-cargo-3
    ],
      "staff-scheduling-amazon-delivery" => %w[
      flexible-shift-system-amazon-delivery-drivers
    ],
      "driver-shortage-amazon-delivery-reward-system-review" => %w[
      optimize-delivery-company-labor-costs
      optimization-of-labor-costs-for-delivery-companies
      optimal-dispatch-staff-allocation
      visualizing-labor-costs-in-delivery-companies
    ],
      "amazon-driver-complete-guide-delivery-hiring" => %w[
      amazon-dsp-recruitment-process-review
      failure-proof-delivery-driver-recruitment-checklist
      common-failures-in-hiring-amazon-delivery-drivers
    ],
      "amazon-delivery-driver-retention-strategies" => %w[
      foreign-worker-retention-amazon-delivery
      foreign-driver-labor-environment
      improving-retention-rate-in-delivery-companies
    ],
      "foreign-recruitment-legal-considerations-amazon-delivery" => %w[
      foreign-driver-recruitment-legal-considerations
    ],
      "challenges-and-solutions-in-foreign-recruitment-for-amazon-delivery-companies" => %w[
      hiring-foreign-drivers-amazon-delivery
    ],
      "amazon-delivery-permanent-resident-visa-system" => %w[
      merits-demerits-permanent-resident-visa-delivery-industry
    ],
      "warehouse-hiring-methods-job-agency-placement" => %w[
      warehouse-staffing-agency-posting-placement
      warehouse-retention-onboarding
      warehouse-hiring-cost-comparison
      warehouse-fulltime-hiring-alternatives
      warehouse-early-night-shift-hiring
      warehouse-inbound-outbound-scope
      warehouse-packing-sorting-hiring-methods
      warehouse-job-posting-no-applicants
    ],
      "restaurant-hiring-methods-job-agency-placement" => %w[
      restaurant-staffing-agency-posting-placement
      restaurant-retention-onboarding
      restaurant-hiring-cost-comparison
      restaurant-fulltime-hiring-alternatives
      restaurant-lunch-hall-kitchen-hiring
      restaurant-evening-weekend-staff-hiring
      restaurant-job-posting-no-applicants
    ],
      "hotel-hiring-methods-job-dispatch-agency-outsourcing" => %w[
      hotel-staffing-dispatch-vs-agency-vs-job-posting
      hotel-hiring-retention-onboarding
      hotel-hiring-cost-job-ads-dispatch-agency
      hotel-fulltime-hiring-hard-alternative-staffing
      ryokan-staffing-shortage-hiring
      hotel-job-posting-no-applicants-fix-conditions
      hotel-room-cleaning-outsourcing-scope
      hotel-cleaning-staff-hiring-methods
    ],
      "factory-hiring-methods-job-dispatch-foreign-talent" => %w[
      factory-staffing-dispatch-vs-job-posting-vs-agency
      factory-job-site-selection-before-posting
      factory-hiring-retention-onboarding-system
      factory-hiring-cost-job-ads-dispatch-agency
      factory-fulltime-hiring-hard-alternative-staffing
      factory-light-work-staffing-inspection-packing
      factory-night-shift-staffing-hiring-improvement
      factory-continuous-staffing-busy-season-plan
      factory-job-posting-no-applicants-fix-conditions
    ],
      "english-school-hiring-methods-job-dispatch-agency" => %w[
      english-school-dispatch-agency-job-posting
      language-school-dispatch-agency-job-posting
      language-school-hiring-methods-job-dispatch-agency
      english-school-teacher-retention-onboarding
      english-school-hiring-cost-comparison
      english-school-fulltime-teacher-alternatives
      english-school-evening-weekend-teacher-hiring
      english-teacher-hiring-dispatch-outsourcing-direct
      english-school-job-posting-no-applicants
      language-school-group-lesson-teacher-hiring
      language-school-teacher-retention-onboarding
      language-school-hiring-cost-comparison
      language-school-fulltime-teacher-alternatives
      language-school-evening-weekend-teacher-hiring
      language-teacher-hiring-dispatch-outsourcing-direct
      language-school-job-posting-no-applicants
    ],
      "kids-english-teacher-hiring-job-conditions" => %w[
      kids-language-school-teacher-hiring
    ],
      "language-school-lesson-outsourcing-scope" => %w[
      english-lesson-outsourcing-scope
    ],
      "english-school-foreign-teacher-hiring-guide" => %w[
      language-school-foreign-teacher-hiring-guide
    ],
      "foreign-employment-what-and-how-employers" => %w[
      how-to-hire-foreign-workers-in-japan-visa-subsidy-reception-system
      foreign-national-employment-planning-execution-steps
      foreign-worker-employment-cost-investment-plan
      success-cases-foreign-worker-employment-by-industry
      foreign-worker-employment-trends-and-future-outlook
    ],
      "work-allowed-by-residence-status-for-employers" => %w[
      work-visa-types-list-for-employers
      foreign-worker-visa-statuses-and-application-procedures
      foreign-national-employment-status-of-residence-acquisition-methods-and-cautions
      foreign-employment-jobs-by-status
      long-stay-visa-how-to-identify-visa-status-and-work-eligibility
    ],
      "what-is-ikusei-shuro-from-skill-training" => %w[
      ikeikensei-roiko-seido-2027-prep-for-companies
      ikum-ju-ro-and-training-workforce-what-is-it-skill-practice-differences
      tokutei-gino-ikusei-shuro-primary-sources
    ],
      "tokutei-gino-1go-vs-ikusei-shuro" => %w[
      tokutei-gino-vs-ikusei-shuro-procedures
      tokutei-gino-ikusei-shuro-how-to-choose
    ],
      "foreign-worker-employment-subsidy-comparison-selection-guide" => %w[
      foreign-worker-employment-subsidies-latest-and-how-to-use
      foreign-worker-employment-subsidy-types-and-application-procedure
    ],
      "permanent-resident-work-jobs-employers-check" => %w[
      hiring-immigrants-with-permanent-residence-visa-employment-restrictions-and-hr-p
    ],
      "japanese-spouse-visa-employment-checkpoints" => %w[
      foreign-spouse-of-japanese-work-jobs-employers
    ],
      "long-term-resident-teijusha-work-jobs-employers" => %w[
      teiju-visa-eligibility-employment-restrictions
    ],
      "dependent-family-stay-part-time-work-permission" => %w[
      family-stay-visa-work-permission-qualification-gai-katsudo
    ],
      "study-visa-work-permitted-28-hours-qualification-status-companies-notice" => %w[
      student-status-part-time-work-permission-28hours
    ],
      "tokutei-katsudo-visa-types-identification-employment-cases" => %w[
      designated-activities-work-jobs-designation-paper
    ],
      "gijutsu-jinbun-kokusai-business-visa-requirements-job-description" => %w[
      engineer-humanities-international-work-jobs-scope
    ],
      "technical-intern-training-work-jobs-plan-scope" => %w[
      skill-training-visa-requirements-transition-to-training-practice-employment
    ],
      "specified-skilled-worker-work-jobs-field-scope" => %w[
      tokutei-gino-visa-requirements-and-reception-notes-for-companies
      tokutei-gino-1-visa-requirements-target-fields-5-years-support-obligations
    ],
      "training-and-practice-qualification-target-fields-council-membership-and-occupat" => %w[
      ikusei-shuro-work-jobs-scope-after-2027
    ],
      "ikusei-shuro-tenseki-job-change" => %w[
      transfer-secondment-training-employment-intent-and-restriction-period
    ],
      "kanri-dantai-vs-kanri-shien-kikan" => %w[
      supervisory-support-organizations-vs-supervisory-organizations
    ],
      "ikusei-shuro-plan-certification" => %w[
      training-employment-plan-certification-application-start-and-acceptance-start
    ],
      "ikusei-shuro-staff-roles-acceptance" => %w[
      training-and-employment-support-requirements-structure-staff-and-training-for-fo
      tokutei-gino-ikusei-shuro-workplace-examples
    ],
      "tokutei-gino-ikusei-shuro-cost" => %w[
      training-sending-organizations-and-costs-provisions-and-caps
    ],
      "legal-risk-foreign-employee-employment-measures" => %w[
      foreign-employment-hiring-cautions
      foreign-worker-employment-selection-criteria-points
    ]
    }

    # 統合で親記事が消えるときの、子記事の移し先
    pillar_moves = {
      "language-school-hiring-methods-job-dispatch-agency" => "english-school-hiring-methods-job-dispatch-agency",
      "how-to-hire-foreign-workers-in-japan-visa-subsidy-reception-system" => "foreign-employment-what-and-how-employers",
      "work-visa-types-list-for-employers" => "work-allowed-by-residence-status-for-employers",
      "ikeikensei-roiko-seido-2027-prep-for-companies" => "what-is-ikusei-shuro-from-skill-training",
      "tokutei-gino-vs-ikusei-shuro-procedures" => "what-is-ikusei-shuro-from-skill-training",
      "foreign-worker-labor-dispute-consultation-public-agencies" => "foreign-worker-labor-dispute-consultation-public-agencies"
    }

    titles = {
      "foreign-driver-guide-2026" => "配送会社の外国人ドライバー活用ガイド｜Amazon・ヤマト・日本郵便・佐川の委託配送",
      "foreign-worker-harassment-actions" => "外国人従業員へのハラスメント防止｜企業が取るべき対応",
      "foreign-worker-labor-dispute-consultation-public-agencies" => "外国人従業員の労務トラブル対応｜未払い・ハラスメントと公的窓口",
      "improving-japanese-skills-for-foreign-delivery-personnel" => "外国人ドライバーの日本語力｜住所の漢字を読むために配送会社が確認すること",
      "foreign-employment-onboarding" => "外国人雇用の受け入れ｜入社後に企業が整えること（住民登録・保険・口座の支援）",
      "english-school-hiring-methods-job-dispatch-agency" => "英会話スクール・語学教室の人手不足を解消する採用方法｜求人・派遣・人材紹介・業務委託を比較",
      "legal-risk-foreign-employee-employment-measures" => "外国人を雇うときの注意点と法的リスク｜在留カードの確認と不法就労を防ぐ対策"
    }
    keywords = {
      "foreign-employment-onboarding" => "外国人雇用 受け入れ",
      "foreign-employment-sole-proprietor" => "個人事業主 外国人 雇用",
      "foreign-employment-working-conditions" => "外国人 労働条件",
      "foreign-employment-status-change-and-renewal" => "在留資格 変更 更新 企業",
      "foreign-employment-hello-work-notification" => "外国人雇用状況届出",
      "business-manager-status-allowed-activities-vs-hiring" => "経営管理ビザ できること",
      "skilled-labor-status-work-jobs-vs-gijinkoku" => "技能ビザ 仕事",
      "dependent-family-stay-part-time-work-permission" => "家族滞在 アルバイト",
      "technical-intern-training-work-jobs-plan-scope" => "技能実習 職種",
      "specified-skilled-worker-work-jobs-field-scope" => "特定技能 できる仕事",
      "spouse-of-permanent-resident-work-jobs-employers" => "永住者の配偶者等 就労",
      "long-term-resident-teijusha-work-jobs-employers" => "定住者 就労制限",
      "permanent-resident-work-jobs-employers-check" => "永住者 就労制限",
      "japanese-requirements-for-training-and-employment-level-at-entry-and-course" => "育成就労 日本語要件",
      "transition-from-training-to-specific-skills-1-and-partial-transition" => "育成就労 特定技能 移行",
      "training-and-practice-qualification-target-fields-council-membership-and-occupat" => "育成就労 対象分野",
      "japanese-spouse-visa-employment-checkpoints" => "日本人の配偶者等 就労",
      "employment-of-foreign-nationals-with-refugee-visa-status-check-work-eligibility" => "難民申請中 雇用",
      "tokutei-katsudo-visa-types-identification-employment-cases" => "特定活動ビザ 雇用",
      "tokutei-gino-2-visa-overview-differences-update-family-accompaniment-employers" => "特定技能2号",
      "study-visa-work-permitted-28-hours-qualification-status-companies-notice" => "留学生 アルバイト 28時間",
      "gijutsu-jinbun-kokusai-business-visa-requirements-job-description" => "技人国 要件",
      "foreign-worker-employment-subsidy-comparison-selection-guide" => "外国人雇用 助成金",
      "foreign-worker-employment-documents-procedures-list" => "外国人雇用 必要書類",
      "legal-risk-foreign-employee-employment-measures" => "外国人雇用 注意点",
      "benefits-and-drawbacks-of-employing-foreign-nationals" => "外国人雇用 メリット デメリット",
      "ikusei-shuro-acceptance-procedures" => "育成就労 受け入れ 手続き",
      "tokutei-gino-hiring-criteria" => "特定技能 採用基準",
      "tokutei-gino-retention-support-duty" => "特定技能 支援義務",
      "tokutei-gino-ikusei-shuro-cost" => "特定技能 費用",
      "ikusei-shuro-staff-roles-acceptance" => "育成就労 責任者 指導員",
      "ikusei-shuro-plan-certification" => "育成就労計画 認定",
      "ikusei-shuro-tenseki-job-change" => "育成就労 転籍",
      "registered-support-org-vs-kanri-shien" => "登録支援機関 監理支援機関",
      "skill-training-to-tokutei-gino-transfer" => "技能実習 特定技能 移行",
      "tokutei-gino-acceptance-procedures-order" => "特定技能 受け入れ 手続き",
      "kanri-dantai-vs-kanri-shien-kikan" => "監理団体 監理支援機関 違い",
      "skill-training-to-ikusei-shuro-transition" => "技能実習 育成就労 移行",
      "tokutei-gino-1go-vs-ikusei-shuro" => "特定技能 育成就労 違い",
      "skill-training-until-when-transition" => "技能実習 いつまで",
      "foreign-worker-harassment-actions" => "外国人 ハラスメント 対策",
      "amazon-delivery-permanent-resident-visa-system" => "永住者 ドライバー 採用",
      "foreign-recruitment-legal-considerations-amazon-delivery" => "外国人ドライバー 採用 注意点",
      "challenges-and-solutions-in-foreign-recruitment-for-amazon-delivery-companies" => "配送会社 外国人採用 課題",
      "improving-japanese-skills-for-foreign-delivery-personnel" => "外国人ドライバー 日本語",
      "foreign-driver-employment-contract-guide" => "外国人ドライバー 雇用契約",
      "foreign-driver-training-program" => "外国人ドライバー 研修",
      "staff-scheduling-amazon-delivery" => "Amazon配送 シフト",
      "driver-shortage-amazon-delivery-reward-system-review" => "配送ドライバー 報酬",
      "efficient-amazon-delivery-driver-training-program" => "配送ドライバー 教育",
      "amazon-delivery-driver-retention-strategies" => "配送ドライバー 定着",
      "amazon-delivery-cargo" => "Amazon配送 業務委託 請負",
      "amazon-driver-complete-guide-delivery-hiring" => "Amazon配送ドライバー 採用",
      "amazon-dsp-driver-cargo" => "Amazon DSP ドライバー不足",
      "warehouse-foreign-talent-hiring-guide" => "倉庫 外国人 採用",
      "warehouse-peak-season-hiring-conditions" => "倉庫 繁忙期 採用",
      "warehouse-sorting-hub-picking-packing" => "仕分け 人手不足",
      "warehouse-picking-staff-hiring" => "ピッキングスタッフ 採用",
      "restaurant-foreign-talent-hiring-guide" => "飲食店 外国人 採用",
      "restaurant-prep-dish-work-scope" => "洗い場 仕込み 業務範囲",
      "restaurant-hall-staff-hiring-job-conditions" => "ホールスタッフ 採用",
      "restaurant-kitchen-staff-hiring-methods" => "キッチンスタッフ 採用",
      "restaurant-izakaya-cafe-hiring-conditions" => "居酒屋 人材派遣",
      "english-school-foreign-teacher-hiring-guide" => "外国人講師 採用",
      "native-english-teacher-hiring-conditions" => "ネイティブ講師 採用",
      "corporate-english-teacher-hiring" => "企業向け英会話 講師 採用",
      "kids-english-teacher-hiring-job-conditions" => "子供英会話 講師 採用",
      "language-school-chinese-korean-teacher-hiring" => "中国語講師 採用",
      "language-school-lesson-outsourcing-scope" => "語学教室 業務委託",
      "hotel-foreign-talent-hiring-guide" => "ホテル 外国人 採用",
      "hotel-front-desk-hiring-success" => "ホテルフロント 採用",
      "hotel-kitchen-staff-hiring-conditions" => "ホテル 調理スタッフ 採用",
      "hotel-night-shift-staffing-hiring" => "ホテル 夜勤 採用",
      "factory-foreign-talent-hiring-checklist" => "工場 外国人 採用",
      "factory-foreign-talent-onboarding-training-instructions" => "工場 外国人 受け入れ",
      "factory-line-worker-hiring-job-conditions" => "ライン作業員 採用",
      "factory-food-plant-staffing-shortage-hiring" => "食品工場 人手不足",
      "factory-auto-plant-stable-hiring-manufacturing" => "自動車工場 採用",
      "warehouse-hiring-methods-job-agency-placement" => "物流倉庫 人手不足",
      "restaurant-hiring-methods-job-agency-placement" => "飲食店 人手不足",
      "english-school-hiring-methods-job-dispatch-agency" => "英会話講師 採用",
      "hotel-hiring-methods-job-dispatch-agency-outsourcing" => "ホテル 人手不足",
      "factory-hiring-methods-job-dispatch-foreign-talent" => "工場 人手不足",
      "foreign-employment-what-and-how-employers" => "外国人雇用",
      "work-allowed-by-residence-status-for-employers" => "在留資格 働ける仕事",
      "foreign-worker-labor-dispute-consultation-public-agencies" => "外国人 労務トラブル",
      "what-is-ikusei-shuro-from-skill-training" => "育成就労とは",
      "amazon-delivery-talent-shortage-complete-guide" => "Amazon配送 人材不足",
      "foreign-driver-guide-2026" => "外国人ドライバー 配送"
    }
    # 企業向けに書き直す記事は、記事の対象（中分類）を企業向けにする
    sub_genres = {
      "foreign-worker-harassment-actions" => "foreign_hiring",
      "foreign-worker-labor-dispute-consultation-public-agencies" => "foreign_hiring",
      "foreign-employment-onboarding" => "foreign_hiring",
      "improving-japanese-skills-for-foreign-delivery-personnel" => "delivery_partner"
    }
    new_articles = [
      ["ヤマト 委託ドライバー", "ヤマト運輸の委託配送会社のドライバー確保｜外国人材を受け入れるときの確認点"],
      ["日本郵便 委託 ドライバー", "日本郵便の集配委託会社の人材確保｜外国人ドライバーを採用する前に確認すること"],
      ["佐川 協力会社 ドライバー", "佐川急便の協力会社のドライバー不足対策｜外国人材の活用と注意点"]
    ]
    keep_children = %w[
      foreign-employment-onboarding
      foreign-employment-sole-proprietor
      foreign-employment-working-conditions
      foreign-employment-status-change-and-renewal
      foreign-employment-hello-work-notification
      business-manager-status-allowed-activities-vs-hiring
      skilled-labor-status-work-jobs-vs-gijinkoku
      dependent-family-stay-part-time-work-permission
      technical-intern-training-work-jobs-plan-scope
      specified-skilled-worker-work-jobs-field-scope
      spouse-of-permanent-resident-work-jobs-employers
      long-term-resident-teijusha-work-jobs-employers
      permanent-resident-work-jobs-employers-check
      japanese-requirements-for-training-and-employment-level-at-entry-and-course
      transition-from-training-to-specific-skills-1-and-partial-transition
      training-and-practice-qualification-target-fields-council-membership-and-occupat
      japanese-spouse-visa-employment-checkpoints
      employment-of-foreign-nationals-with-refugee-visa-status-check-work-eligibility
      tokutei-katsudo-visa-types-identification-employment-cases
      tokutei-gino-2-visa-overview-differences-update-family-accompaniment-employers
      study-visa-work-permitted-28-hours-qualification-status-companies-notice
      gijutsu-jinbun-kokusai-business-visa-requirements-job-description
      foreign-worker-employment-subsidy-comparison-selection-guide
      foreign-worker-employment-documents-procedures-list
      legal-risk-foreign-employee-employment-measures
      benefits-and-drawbacks-of-employing-foreign-nationals
      ikusei-shuro-acceptance-procedures
      tokutei-gino-hiring-criteria
      tokutei-gino-retention-support-duty
      tokutei-gino-ikusei-shuro-cost
      ikusei-shuro-staff-roles-acceptance
      ikusei-shuro-plan-certification
      ikusei-shuro-tenseki-job-change
      registered-support-org-vs-kanri-shien
      skill-training-to-tokutei-gino-transfer
      tokutei-gino-acceptance-procedures-order
      kanri-dantai-vs-kanri-shien-kikan
      skill-training-to-ikusei-shuro-transition
      tokutei-gino-1go-vs-ikusei-shuro
      skill-training-until-when-transition
      foreign-worker-harassment-actions
      amazon-delivery-permanent-resident-visa-system
      foreign-recruitment-legal-considerations-amazon-delivery
      challenges-and-solutions-in-foreign-recruitment-for-amazon-delivery-companies
      improving-japanese-skills-for-foreign-delivery-personnel
      foreign-driver-employment-contract-guide
      foreign-driver-training-program
      staff-scheduling-amazon-delivery
      driver-shortage-amazon-delivery-reward-system-review
      efficient-amazon-delivery-driver-training-program
      amazon-delivery-driver-retention-strategies
      amazon-delivery-cargo
      amazon-driver-complete-guide-delivery-hiring
      amazon-dsp-driver-cargo
      warehouse-foreign-talent-hiring-guide
      warehouse-peak-season-hiring-conditions
      warehouse-sorting-hub-picking-packing
      warehouse-picking-staff-hiring
      restaurant-foreign-talent-hiring-guide
      restaurant-prep-dish-work-scope
      restaurant-hall-staff-hiring-job-conditions
      restaurant-kitchen-staff-hiring-methods
      restaurant-izakaya-cafe-hiring-conditions
      english-school-foreign-teacher-hiring-guide
      native-english-teacher-hiring-conditions
      corporate-english-teacher-hiring
      kids-english-teacher-hiring-job-conditions
      language-school-chinese-korean-teacher-hiring
      language-school-lesson-outsourcing-scope
      hotel-foreign-talent-hiring-guide
      hotel-front-desk-hiring-success
      hotel-kitchen-staff-hiring-conditions
      hotel-night-shift-staffing-hiring
      factory-foreign-talent-hiring-checklist
      factory-foreign-talent-onboarding-training-instructions
      factory-line-worker-hiring-job-conditions
      factory-food-plant-staffing-shortage-hiring
      factory-auto-plant-stable-hiring-manufacturing
      foreign-employment-coe-from-abroad
      foreign-worker-unpaid-wages-consultation-hotlines
    ]
    keep_pillars = %w[
      warehouse-hiring-methods-job-agency-placement
      restaurant-hiring-methods-job-agency-placement
      english-school-hiring-methods-job-dispatch-agency
      hotel-hiring-methods-job-dispatch-agency-outsourcing
      factory-hiring-methods-job-dispatch-foreign-talent
      foreign-employment-what-and-how-employers
      work-allowed-by-residence-status-for-employers
      foreign-worker-labor-dispute-consultation-public-agencies
      what-is-ikusei-shuro-from-skill-training
      amazon-delivery-talent-shortage-complete-guide
      foreign-driver-guide-2026
    ]

    # 書き直すのは、企業の担当者が実際に検索する疑問に答える記事と親記事（2026-12-22 了承）
    rewrite_children = %w[
      foreign-employment-onboarding
      foreign-employment-sole-proprietor
      foreign-employment-working-conditions
      foreign-employment-status-change-and-renewal
      foreign-employment-hello-work-notification
      business-manager-status-allowed-activities-vs-hiring
      skilled-labor-status-work-jobs-vs-gijinkoku
      dependent-family-stay-part-time-work-permission
      technical-intern-training-work-jobs-plan-scope
      specified-skilled-worker-work-jobs-field-scope
      spouse-of-permanent-resident-work-jobs-employers
      long-term-resident-teijusha-work-jobs-employers
      permanent-resident-work-jobs-employers-check
      japanese-requirements-for-training-and-employment-level-at-entry-and-course
      transition-from-training-to-specific-skills-1-and-partial-transition
      training-and-practice-qualification-target-fields-council-membership-and-occupat
      japanese-spouse-visa-employment-checkpoints
      employment-of-foreign-nationals-with-refugee-visa-status-check-work-eligibility
      tokutei-katsudo-visa-types-identification-employment-cases
      tokutei-gino-2-visa-overview-differences-update-family-accompaniment-employers
      study-visa-work-permitted-28-hours-qualification-status-companies-notice
      gijutsu-jinbun-kokusai-business-visa-requirements-job-description
      foreign-worker-employment-subsidy-comparison-selection-guide
      foreign-worker-employment-documents-procedures-list
      legal-risk-foreign-employee-employment-measures
      benefits-and-drawbacks-of-employing-foreign-nationals
      ikusei-shuro-acceptance-procedures
      tokutei-gino-hiring-criteria
      tokutei-gino-retention-support-duty
      tokutei-gino-ikusei-shuro-cost
      ikusei-shuro-staff-roles-acceptance
      ikusei-shuro-plan-certification
      ikusei-shuro-tenseki-job-change
      registered-support-org-vs-kanri-shien
      skill-training-to-tokutei-gino-transfer
      tokutei-gino-acceptance-procedures-order
      kanri-dantai-vs-kanri-shien-kikan
      skill-training-to-ikusei-shuro-transition
      tokutei-gino-1go-vs-ikusei-shuro
      skill-training-until-when-transition
      foreign-worker-harassment-actions
      amazon-delivery-permanent-resident-visa-system
      foreign-recruitment-legal-considerations-amazon-delivery
      challenges-and-solutions-in-foreign-recruitment-for-amazon-delivery-companies
      improving-japanese-skills-for-foreign-delivery-personnel
      foreign-driver-employment-contract-guide
      foreign-driver-training-program
      staff-scheduling-amazon-delivery
      driver-shortage-amazon-delivery-reward-system-review
      efficient-amazon-delivery-driver-training-program
      amazon-delivery-driver-retention-strategies
      amazon-delivery-cargo
      amazon-driver-complete-guide-delivery-hiring
      amazon-dsp-driver-cargo
      warehouse-foreign-talent-hiring-guide
      warehouse-peak-season-hiring-conditions
      warehouse-sorting-hub-picking-packing
      warehouse-picking-staff-hiring
      restaurant-foreign-talent-hiring-guide
      restaurant-prep-dish-work-scope
      restaurant-hall-staff-hiring-job-conditions
      restaurant-kitchen-staff-hiring-methods
      restaurant-izakaya-cafe-hiring-conditions
      english-school-foreign-teacher-hiring-guide
      native-english-teacher-hiring-conditions
      corporate-english-teacher-hiring
      kids-english-teacher-hiring-job-conditions
      language-school-chinese-korean-teacher-hiring
      language-school-lesson-outsourcing-scope
      hotel-foreign-talent-hiring-guide
      hotel-front-desk-hiring-success
      hotel-kitchen-staff-hiring-conditions
      hotel-night-shift-staffing-hiring
      factory-foreign-talent-hiring-checklist
      factory-foreign-talent-onboarding-training-instructions
      factory-line-worker-hiring-job-conditions
      factory-food-plant-staffing-shortage-hiring
      factory-auto-plant-stable-hiring-manufacturing
    ]

    # --- 0. 対象の確認 ---
    abort("[jwork] 書き直し対象に残す記事以外が含まれています") unless (rewrite_children - keep_children).empty?
    all_slugs = merge.keys + merge.values.flatten + keep_children + keep_pillars
    missing = all_slugs.uniq.reject { |s| find.call(s) }
    abort("[jwork] 見つからない記事があります: #{missing.join(' ')}") if missing.any?
    other_genre = all_slugs.uniq.map { |s| find.call(s) }.reject { |c| GenreRegistry.equivalent_keys(genre_key).include?(c.genre.to_s) }
    abort("[jwork] 外国人ジャンル以外の記事が含まれています: #{other_genre.map(&:code).join(' ')}") if other_genre.any?
    log.call("対象記事 #{all_slugs.uniq.size}本を確認しました")

    # --- 1. ジャンル設定（Search Consoleの取り込み先に j-work.jp を加える・配送の対象を広げる） ---
    genre = ServiceGenre.find_by(client_id: nil, key: genre_key) || abort("[jwork] ジャンル cargo が見つかりません")
    hosts = Array(genre.hosts).map(&:to_s)
    unless hosts.include?("j-work.jp")
      log.call("ジャンルのホスト: #{hosts.join(',')} → #{(hosts + ['j-work.jp']).join(',')}")
      genre.update!(hosts: hosts + ["j-work.jp"]) unless dry
    end
    subs = (genre.sub_categories || {}).deep_dup
    dp = subs["delivery_partner"] || subs[:delivery_partner]
    new_target = "Amazon・ヤマト運輸・日本郵便・佐川急便の配送を受託し、外国人ドライバーの確保・定着に課題がある配送会社"
    if dp.is_a?(Hash) && dp["target"] != new_target
      log.call("配送の対象: #{dp['target']} → #{new_target}")
      unless dry
        dp["target"] = new_target
        genre.update!(sub_categories: subs)
      end
    end

    # 登録人数（ユーザー確認：現在4,000人）
    new_sp = genre.strong_points.to_s.gsub("登録3,000人", "登録4,000人")
    if new_sp != genre.strong_points.to_s
      log.call("強み: #{genre.strong_points} → #{new_sp}")
      genre.update!(strong_points: new_sp) unless dry
    end
    subs_n = (genre.reload.sub_categories || {}).deep_dup
    changed = false
    subs_n.each_value do |sub|
      next unless sub.is_a?(Hash)
      %w[strengths].each do |k|
        v = sub[k].to_s
        nv = v.gsub("登録3,000人", "登録4,000人").gsub("求職者3,000人", "求職者4,000人")
        next if nv == v
        log.call("中分類の強み: #{v} → #{nv}")
        sub[k] = nv
        changed = true
      end
    end
    genre.update!(sub_categories: subs_n) if changed && !dry

    # --- 2. 統合する記事を非公開に ---
    count = 0
    merge.each do |target, slugs|
      slugs.each do |s|
        c = find.call(s)
        abort("[jwork] 転送先が未設定です: #{s}") if ColumnRedirects.target_for(s) != target
        next unless c.published?
        count += 1
        c.unpublish! unless dry
      end
    end
    log.call("非公開: #{count}本（転送先は config/column_redirects.yml）")

    # --- 3. 親子の付け替え ---
    ikusei = find.call("what-is-ikusei-shuro-from-skill-training")
    if ikusei.article_type != "pillar" || ikusei.parent_id.present?
      log.call("親記事に変更: #{ikusei.code}")
      ikusei.update_columns(article_type: "pillar", parent_id: nil) unless dry
    end
    unpublished_ids = merge.values.flatten.map { |s| find.call(s).id }
    moved = 0
    (keep_children + keep_pillars).each do |s|
      c = find.call(s)
      next if c.article_type == "pillar" || c.parent_id.blank?
      parent = Column.find_by(id: c.parent_id)
      next unless parent && unpublished_ids.include?(parent.id)
      to = pillar_moves[parent.code.to_s] || pillar_moves[parent.public_code.to_s]
      if to.blank?
        log.call("親が非公開になるが移し先が未定: #{s}（親 #{parent.code}）→ 親なしにします")
        c.update_columns(parent_id: nil) unless dry
      else
        moved += 1
        c.update_columns(parent_id: find.call(to).id) unless dry
      end
    end
    log.call("親の付け替え: #{moved}本")

    # --- 4. タイトル・狙う語句・記事の対象 ---
    titles.each do |s, t|
      c = find.call(s)
      next if c.title == t
      log.call("タイトル: #{c.title} → #{t}")
      c.update_columns(title: t) unless dry
    end
    keywords.each do |s, k|
      c = find.call(s)
      next if c.try(:target_keyword) == k && c.try(:target_keyword_source) == "manual"
      c.update_columns(target_keyword: k, target_keyword_source: "manual") unless dry
    end
    sub_genres.each do |s, sg|
      c = find.call(s)
      next if c.sub_genre.to_s == sg
      c.update_columns(sub_genre: sg) unless dry
    end

    if dry || ENV["SKIP_GENERATE"].present?
      log.call(dry ? "DRY_RUN のため、ここで終了（新規作成・書き直しは行っていません）" : "SKIP_GENERATE のため、新規作成・書き直しは行いません")
      next
    end

    # --- 5. 新規3本（配送の親記事の子、公開はしない） ---
    driver_pillar = find.call("foreign-driver-guide-2026")
    new_articles.each do |kw, title|
      if Column.where(genre: genre_key, title: title).exists?
        log.call("新規: 作成済みのため飛ばします #{title}")
        next
      end
      col = Column.create!(title: title, keyword: kw, genre: genre_key, article_type: "child", parent_id: driver_pillar.id,
                           status: "draft", language: "ja", sub_genre: "delivery_partner")
      col.update_columns(target_keyword: kw, target_keyword_source: "manual")
      started = Time.current
      begin
        col.update_columns(generation_status: "generating")
        GptGenerationLocale.with_language(col) { SeoArticlePipeline.generate!(col) }
        col.reload.update_columns(generation_status: "completed")
        log.call("新規 id=#{col.id} score=#{col.quality_score} slug=#{col.code} (#{(Time.current - started).round}秒) #{title}")
      rescue StandardError => e
        col.update_columns(generation_status: "failed")
        log.call("新規 失敗 #{e.class}: #{e.message.truncate(300)} #{title}")
      end
    end

    # --- 6. 書き直し（子記事 → 親記事の順。80点未満は元の本文のまま） ---
    rewrite = rewrite_children + keep_pillars
    if (from = ENV["REWRITE_FROM"]).present? && (i = rewrite.index(from))
      rewrite = rewrite[i..]
    end
    log.call("書き直し #{rewrite.size}本を開始")
    Rake::Task["columns:rewrite"].reenable
    Rake::Task["columns:rewrite"].invoke(rewrite.join(" "))
    log.call("ALL_DONE")
  end
end
