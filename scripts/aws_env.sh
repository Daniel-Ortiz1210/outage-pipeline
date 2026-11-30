# Sourced by the scripts in this folder. If AWS_PROFILE / AWS_REGION are not set
# in the shell, take them from the repo's .env (the same values the Makefile
# uses). Only these two variables are read: EIA_API_KEY in .env is never loaded.
# A profile exported in the shell (e.g. a persona profile) always wins.
_repo_env="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.env"
if [[ -f "$_repo_env" ]]; then
  if [[ -z "${AWS_PROFILE:-}" && -z "${AWS_ACCESS_KEY_ID:-}" ]]; then
    _p="$(grep -E '^AWS_PROFILE=' "$_repo_env" | tail -1 | cut -d= -f2- | tr -d '\r"'"'"'[:space:]')"
    [[ -n "$_p" ]] && export AWS_PROFILE="$_p"
  fi
  if [[ -z "${AWS_REGION:-}" ]]; then
    _r="$(grep -E '^AWS_REGION=' "$_repo_env" | tail -1 | cut -d= -f2- | tr -d '\r"'"'"'[:space:]')"
    [[ -n "$_r" ]] && export AWS_REGION="$_r"
  fi
fi
export AWS_REGION="${AWS_REGION:-us-east-1}"
unset _repo_env _p _r
