# Releasing Foldera

Tag a commit on `main` after its CI run has started. The Release workflow waits for that run, then builds, signs and publishes:

```bash
git tag v0.2.0
git push origin v0.2.0
```

## One-time setup

The workflow names the secrets it needs. Both keys below are in the release manager's login keychain. **Back them up**: they can't be recreated.

**Signing certificate.** `foldera-release` is a self-signed Code Signing certificate (20-year validity) from Keychain Access ▸ Certificate Assistant ▸ Create a Certificate. Export it as a `.p12` and store it, base64-encoded, in `FOLDERA_SIGNING_P12`, with its password in `FOLDERA_SIGNING_P12_PASSWORD`. Replacing it makes every installed copy ask for Full Disk Access again.

**Update key.** Created with Sparkle's `generate_keys --account foldera`; the public half is `SPARKLE_PUBLIC_KEY` in `project.yml`. If it is lost or changed, installed copies can't accept any further update and users must reinstall by hand. To add the private half to the repository (`generate_keys` is there after one `scripts/make-dmg.sh` run):

```bash
build.noindex/release/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account foldera -x sparkle-private-key
gh secret set SPARKLE_PRIVATE_KEY < sparkle-private-key
rm sparkle-private-key
```
