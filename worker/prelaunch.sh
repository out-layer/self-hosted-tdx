# The worker image is private: log in to its registry before docker compose pulls it.
# dstack's app-compose.sh sources this script with the decrypted env. DSTACK_DOCKER_USERNAME and
# DSTACK_DOCKER_PASSWORD (a read-only token of the image) come from the encrypted env, never from
# the measured compose; the worker container is not given them. The login lives in /tmp, in memory.
if [ -z "${DSTACK_DOCKER_USERNAME:-}" ] || [ -z "${DSTACK_DOCKER_PASSWORD:-}" ]; then
    echo "The worker image is private: DSTACK_DOCKER_USERNAME and DSTACK_DOCKER_PASSWORD are missing from the worker env"
    dstack-util notify-host -e "boot.error" -d "registry credentials missing" || true
    exit 1
fi
export DOCKER_CONFIG=/tmp/.docker
mkdir -p "$DOCKER_CONFIG"
chmod 700 "$DOCKER_CONFIG"
if ! printf '%s' "$DSTACK_DOCKER_PASSWORD" | docker login --username "$DSTACK_DOCKER_USERNAME" --password-stdin "${DSTACK_DOCKER_REGISTRY:-docker.io}" >/dev/null; then
    echo "Registry login failed: ${DSTACK_DOCKER_REGISTRY:-docker.io} as $DSTACK_DOCKER_USERNAME"
    dstack-util notify-host -e "boot.error" -d "registry login failed" || true
    exit 1
fi
unset DSTACK_DOCKER_PASSWORD
echo "Registry login: ${DSTACK_DOCKER_REGISTRY:-docker.io} as $DSTACK_DOCKER_USERNAME"
