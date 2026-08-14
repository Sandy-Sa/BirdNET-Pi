# this should only contain functions and assignments, ie source install.sh should not have side effects.

# The venv path is baked into the service templates, config.php and several
# scripts, so keep uv's environment exactly where pip used to put it.
export UV_PROJECT_ENVIRONMENT=$HOME/BirdNET-Pi/birdnet

# Install to /usr/local/bin so root and the birdnet user share one uv; the
# updater runs as root while the venv must stay owned by the birdnet user.
get_uv () {
  export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
  command -v uv &> /dev/null && return 0
  if [ "$EUID" == 0 ]; then
    curl -LsSf https://astral.sh/uv/install.sh | UV_INSTALL_DIR=/usr/local/bin sh || return 1
  else
    curl -LsSf https://astral.sh/uv/install.sh | sh || return 1
  fi
  command -v uv &> /dev/null
}

# Resolve the environment from uv.lock. --frozen fails rather than re-resolving,
# so an install can never silently pick up a dependency set that was never
# tested. install_birdnet.sh calls this as the birdnet user and
# update_birdnet_snippets.sh calls it as root, hence the drop back to $USER.
sync_birdnet_env () {
  get_uv || { echo "Could not install uv"; return 1; }
  local uv_bin
  uv_bin=$(command -v uv)
  if [ "$EUID" == 0 ] && [ -n "$USER" ] && [ "$USER" != root ]; then
    sudo -u "$USER" env HOME="$HOME" \
      UV_PROJECT_ENVIRONMENT="$UV_PROJECT_ENVIRONMENT" \
      "$uv_bin" sync --project "$HOME/BirdNET-Pi" --frozen --no-dev
  else
    "$uv_bin" sync --project "$HOME/BirdNET-Pi" --frozen --no-dev
  fi
}

install_birdnet_mount() {
  TMP_MOUNT=$(systemd-escape -p --suffix=mount "$RECS_DIR/StreamData")
  cat << EOF > $HOME/BirdNET-Pi/templates/$TMP_MOUNT
[Unit]
Description=Birdnet tmpfs for transient files
ConditionPathExists=$RECS_DIR/StreamData

[Mount]
What=tmpfs
Where=$RECS_DIR/StreamData
Type=tmpfs
Options=mode=1777,nosuid,nodev

[Install]
WantedBy=multi-user.target
EOF
  ln -sf $HOME/BirdNET-Pi/templates/$TMP_MOUNT /usr/lib/systemd/system
}

install_tmp_mount() {
  STATE=$(systemctl is-enabled tmp.mount 2>&1 | grep -E '(enabled|disabled|static)')
  ! [ -f /usr/share/systemd/tmp.mount ] && echo "Warning: no /usr/share/systemd/tmp.mount found"
  if [ -z $STATE ]; then
    cp -f /usr/share/systemd/tmp.mount /etc/systemd/system/tmp.mount
    systemctl daemon-reload
    systemctl enable tmp.mount
  else
    echo "tmp.mount is $STATE, skipping"
  fi
}
