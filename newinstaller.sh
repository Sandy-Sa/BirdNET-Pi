#!/usr/bin/env bash

if [ "$EUID" == 0 ]
  then echo "Please run as a non-root user."
  exit
fi

if [ "$(uname -m)" != "aarch64" ] && [ "$(uname -m)" != "x86_64" ];then
  echo "BirdNET-Pi requires a 64-bit OS.
It looks like your operating system is using $(uname -m),
but would need to be aarch64."
  exit 1
fi

# pyproject.toml requires >=3.11,<3.14, and the prebuilt tflite_runtime wheels
# only cover cp311-cp313. The old FORCE_BULLSEYE override is gone with it:
# on Python 3.9 the dependency resolve now fails outright, so refuse up front
# rather than partway through the install.
if ! python3 -c "import sys; sys.exit(0 if (3,11) <= sys.version_info < (3,14) else 1)" ;then
  echo "### BirdNET-Pi requires Python 3.11-3.13 (Bookworm or Trixie).
You have $(python3 -c 'import sys; print(".".join(map(str, sys.version_info[:3])))'). ###"
  exit 1
fi

# we require passwordless sudo
sudo -K
if ! sudo -n true; then
    echo "Passwordless sudo is not working. Aborting"
    exit
fi

# Simple new installer
HOME=$HOME
USER=$USER

export HOME=$HOME
export USER=$USER

PACKAGES_MISSING=
for cmd in git jq ; do
  if ! which $cmd &> /dev/null;then
      PACKAGES_MISSING="${PACKAGES_MISSING} $cmd"
  fi
done
if [[ ! -z $PACKAGES_MISSING ]] ; then
  sudo apt update
  sudo apt -y install $PACKAGES_MISSING
fi

branch=main
git clone -b $branch --depth=1 https://github.com/Sandy-Sa/BirdNET-Pi.git ${HOME}/BirdNET-Pi &&

$HOME/BirdNET-Pi/scripts/install_birdnet.sh
if [ ${PIPESTATUS[0]} -eq 0 ];then
  echo "Installation completed successfully"
  sudo reboot
else
  echo "The installation exited unsuccessfully."
  exit 1
fi
