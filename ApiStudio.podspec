Pod::Spec.new do |s|
  s.name             = 'ApiStudio'
  s.version          = '0.2.0' # keep in step with ApiStudio.sdkVersion
  s.summary          = 'API logs, crashes and errors from your iOS app, in the API Studio portal.'
  s.description      = <<-DESC
    Captures URLSession traffic (URLSession.shared, custom sessions and Alamofire), uncaught
    NSExceptions and fatal signals, and handled errors, and sends them to API Studio
    (apistudio.cloud) with an offline queue and on-device redaction.
  DESC
  s.homepage         = 'https://apistudio.cloud'
  s.license          = { :type => 'MIT', :file => 'LICENSE' }
  s.author           = 'API Studio'
  # Placeholder until the repository exists; nothing is published yet.
  s.source           = { :git => 'https://github.com/prince-saini-dev/api-studio-ios.git', :tag => s.version.to_s }
  s.ios.deployment_target = '13.0'
  s.swift_versions   = ['5.9']
  s.source_files     = 'Sources/ApiStudio/**/*.swift'
  s.frameworks       = 'Foundation', 'Network', 'CoreText'
end
