import os, plistlib, subprocess, shutil, zipfile
from pathlib import Path
from PIL import Image,ImageDraw

os.chdir(Path(__file__).resolve().parent)
sdk=os.getenv('SDKROOT','/tmp/iPhoneOS16.5.sdk')
app=Path('build/Payload/RelayMix.app')
app.mkdir(exist_ok=True,parents=True)
subprocess.run(['clang','-target','arm64-apple-ios15.0','-isysroot',sdk,'-fobjc-arc','-fblocks','-Os','-c','main.m','-o','build/main.o'],check=True)
subprocess.run([os.getenv('LD64','ld64.lld-18'),'-arch','arm64','-platform_version','ios','15.0','16.5','-syslibroot',sdk,'build/main.o','-framework','Foundation','-framework','UIKit','-framework','CoreGraphics','-framework','AuthenticationServices','-framework','WebKit','-lSystem','-lobjc','-o',str(app/'RelayMix')],check=True)
for path in ['index.html','ui.js','transfer.js']:
    shutil.copyfile(path,app/path)
icon=Image.new('RGB',(1000,1000),'#81ecd1')
draw=ImageDraw.Draw(icon)
for i,h in enumerate([100,250,175,275,100]):
    x=200+150*i
    draw.rounded_rectangle((x-44,456-h,x+44,544+h),44,fill='#132923')
for scale in (2,3):
    icon.resize((60*scale,)*2,Image.Resampling.LANCZOS).save(app/f'Icon60@{scale}x.png')
info=dict(CFBundleName='RelayMix',CFBundleDisplayName='RelayMix',CFBundleExecutable='RelayMix',
          CFBundleIdentifier='app.relaymix.ios',CFBundleInfoDictionaryVersion='6.0',
          CFBundleVersion='1',CFBundleShortVersionString='1.0',CFBundlePackageType='APPL',
          CFBundleSupportedPlatforms=['iPhoneOS'],CFBundleDevelopmentRegion='ru',
          CFBundleURLTypes=[dict(CFBundleURLSchemes=['relaymix-ios'],CFBundleURLName='app.relaymix.auth')],
          CFBundleIcons=dict(CFBundlePrimaryIcon=dict(CFBundleIconFiles=['Icon60'])),
          LSRequiresIPhoneOS=True,MinimumOSVersion='15.0',UIDeviceFamily=[1],
          UIRequiredDeviceCapabilities=['arm64'],UILaunchScreen={},UIUserInterfaceStyle='Dark',
          UISupportedInterfaceOrientations=['UIInterfaceOrientationPortrait'])
(app/'Info.plist').write_bytes(plistlib.dumps(info,fmt=plistlib.FMT_BINARY))
with zipfile.ZipFile('RelayMix.ipa','w',zipfile.ZIP_DEFLATED) as z:
    for file in sorted(app.iterdir()):z.write(file,file.relative_to('build'))
with zipfile.ZipFile('RelayMix.ipa') as z:
    assert not z.testzip()
    assert z.getinfo('Payload/RelayMix.app/RelayMix').external_attr >> 16 & 0o111
