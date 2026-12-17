## Summary

- What changed and why?

## Testing

- [ ] `./DevTools/ci-check.sh` passed
- [ ] `cargo fmt --manifest-path engine/Cargo.toml -- --check` passed
- [ ] `cargo clippy --locked --manifest-path engine/Cargo.toml --all-targets -- -D warnings` passed
- [ ] `cargo test --locked --manifest-path engine/Cargo.toml` passed
- [ ] `./build.sh` and `./test.sh` passed
- [ ] `./bridge-test.sh` passed

## Security & Privacy Checklist

- [ ] No hardcoded personal paths, API keys, or secrets
- [ ] All new desktop/file actions respect `SafetyGuard`, `MacTools.resolveSafePath`, and execution modes
- [ ] Errors shown in UI or logs pass through `SecretRedactor`
