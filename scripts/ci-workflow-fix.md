# CI workflow fix waiting on a permission

`.github/workflows/build-ipa.yml` → step `Build SideBotAgent.dylib` passes `-derivedDataPath` together with
`-target`, which xcodebuild rejects (`exit 64`: “The flag -scheme, -testProductsPath, or -xctestrun is required
when specifying -derivedDataPath”). The app's GitHub connection has no `workflows` permission, so the fix cannot be
pushed from here. Apply it by hand (or grant the permission) — replace that step's run block with:

```yaml
          xcodebuild -project SideBot.xcodeproj -target SideBotAgent \
            -configuration Release -sdk iphoneos \
            SYMROOT=build/AgentProducts OBJROOT=build/AgentObj \
            build CODE_SIGNING_ALLOWED=NO 2>&1 | tee agent-build-log.txt | tail -40
          cp build/AgentProducts/Release-iphoneos/SideBotAgent.dylib SideBotAgent.dylib
          codesign -f -s - --timestamp=none SideBotAgent.dylib
          file SideBotAgent.dylib
```

Until then the job ends red at that step, but `package-ipa.sh` has already carried the finished `SideBot.ipa` into
`build-log.txt` as base64, so the IPA is recoverable from the failed run's `build-log` artifact.
