source 'https://github.com/CocoaPods/Specs.git'

platform :ios, '16.0'
use_frameworks!

target 'MediaPlayer' do
  # 播放内核用 SPM VLCKit，不引入 CocoaPods 依赖；
  # 保留空 target 让 pod install 生成 MediaPlayer.xcworkspace
  # 供 GitHub Actions workflow 使用。
end

post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '16.0'
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
      config.build_settings['CODE_SIGNING_REQUIRED'] = 'NO'
    end
  end
end
