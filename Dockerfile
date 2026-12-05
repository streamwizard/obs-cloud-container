# syntax=docker/dockerfile:1.7
# Builds the appliance-lockdown OBS frontend plugin (plugin/) against the
# same PPA's libobs-dev/obs-frontend-api headers, so OBS itself stays an
# unmodified binary install below - only this small .so is compiled.
# Package names here (libobs-dev, the obs-frontend-api dev package, Qt6
# dev package) are best-effort and should be confirmed against what the
# obsproject PPA actually ships before trusting this stage to succeed.
FROM ubuntu:24.04 AS plugin-builder
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        ca-certificates software-properties-common gpg-agent \
 && add-apt-repository -y ppa:obsproject/obs-studio \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
        build-essential cmake ninja-build \
        libobs-dev \
        qt6-base-dev \
 && rm -rf /var/lib/apt/lists/*
COPY plugin /src/plugin
RUN cmake -S /src/plugin -B /src/plugin/build -G Ninja -DCMAKE_BUILD_TYPE=Release \
 && cmake --build /src/plugin/build

FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=all

# The OBS modules removed after the install only add sources that can't work
# in a headless container (no camera, mic or sound card; the only screen is
# OBS itself): ALSA, PulseAudio input/output capture, JACK, display and
# window capture, PipeWire and V4L2 video capture. Audio monitoring into
# obs_sink is part of libobs, not the PulseAudio module, so the viewer keeps
# its sound. The build fails if a module is missing, so a packaging change
# can't silently bring the sources back under a new path.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        ca-certificates software-properties-common gpg-agent \
 && add-apt-repository -y ppa:obsproject/obs-studio \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
        xserver-xorg-core \
        xvfb \
        x11-xserver-utils \
        xauth \
        openbox \
        autocutsel \
        xclip \
        wmctrl xdotool \
        dbus-x11 \
        pulseaudio pulseaudio-utils \
        fonts-dejavu-core \
        libgl1 \
        mesa-utils \
        bubblewrap \
        rsync \
        wget \
        curl \
        libegl1 \
        libgles2 \
        obs-studio \
 && for m in linux-alsa linux-pulseaudio linux-jack linux-capture linux-pipewire linux-v4l2; do \
        test -f "/usr/lib/x86_64-linux-gnu/obs-plugins/$m.so" \
            || { echo "OBS module $m not found; update this list" >&2; exit 1; }; \
        rm -f "/usr/lib/x86_64-linux-gnu/obs-plugins/$m.so"; \
        rm -rf "/usr/share/obs/obs-plugins/$m"; \
    done \
 && apt-get purge -y software-properties-common gpg-agent \
 && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/*

# The OBS line the StreamWizard Live plugin supports. The PPA keeps only its
# newest obs-studio, so an apt pin (obs-studio=<version>) would stop
# resolving; the build checks the installed version instead and fails on
# another line. Keep this equal to apps/obs-plugin/SUPPORTED_OBS in
# streamwizard-live; how to move to a new OBS version is in that repo's
# apps/obs-plugin/README.md, "Moving to a new OBS version" (SWIRL-249).
ARG SUPPORTED_OBS=32.2
RUN obs="$(dpkg-query -W -f='${Version}' obs-studio)" \
 && case "$obs" in "$SUPPORTED_OBS".*) echo "OBS $obs (supported line $SUPPORTED_OBS)" ;; \
      *) echo "error: obs-studio $obs is not the supported OBS $SUPPORTED_OBS (build arg SUPPORTED_OBS). Build and test the StreamWizard Live plugin for it first: streamwizard-live apps/obs-plugin/README.md, \"Moving to a new OBS version\"." >&2; exit 1 ;; \
    esac

# VirtualGL lets each per-instance container render OpenGL through the one
# real GPU-bound Xorg ("3D X server", see ROLE=gpu-xserver in entrypoint.sh)
# instead of each container owning the GPU's display/modesetting itself -
# NVIDIA only allows one exclusive DRM master per physical GPU, so N
# containers each running their own nvidia-driven Xorg cannot share one
# card. Not in Ubuntu's apt repos, so pull the official release .deb.
ARG VIRTUALGL_VERSION=3.1.1
RUN wget -q "https://github.com/VirtualGL/virtualgl/releases/download/${VIRTUALGL_VERSION}/virtualgl_${VIRTUALGL_VERSION}_amd64.deb" -O /tmp/virtualgl.deb \
 && apt-get update \
 && apt-get install -y --no-install-recommends /tmp/virtualgl.deb \
 && rm -f /tmp/virtualgl.deb \
 && apt-get purge -y wget \
 && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/*

# Selkies streams the instance's desktop and OBS audio to the browser
# (replaces x11vnc + websockify + noVNC, Jira SW-202). The .deb is a
# self-contained venv under /opt/selkies; --checksum pins the exact build.
ARG SELKIES_VERSION=2.2.1
ARG SELKIES_SHA256=4bc87969acf45951fbf6148b9d7e23717df58411e5a47d361b99b78842caaa8c
ADD --checksum=sha256:${SELKIES_SHA256} \
    https://github.com/selkies-project/selkies/releases/download/${SELKIES_VERSION}/selkies-${SELKIES_VERSION}-ubuntu24.04-amd64.deb \
    /tmp/selkies.deb
RUN chmod 644 /tmp/selkies.deb \
 && apt-get update \
 && apt-get install -y --no-install-recommends /tmp/selkies.deb \
 && rm -rf /var/lib/apt/lists/* /tmp/selkies.deb

# Turn off pcmflux's silence gate. Selkies hard-codes it on, so frames of
# pure digital silence are not sent at all. Over WebSocket that empties the
# browser's jitter buffer on every silent stretch, and it underruns on each
# resume: OBS audio near the noise floor (quiet sources, gaps between clips)
# turns into constant crackle. The grep fails the build if a Selkies upgrade
# moves the line.
RUN sed -i 's/^\(\s*capture\.use_silence_gate = \)True/\1False/' \
        /opt/selkies/lib/python3.12/site-packages/selkies/audio_control.py \
 && grep -q 'capture.use_silence_gate = False' \
        /opt/selkies/lib/python3.12/site-packages/selkies/audio_control.py

# Plugins are supplied at runtime via the OBS config S3 template
# (obs-templates/default/plugins/) which pullObsConfig merges into every
# instance's ~/.config/obs-studio on each start. No image rebuild needed
# to add or update plugins — update S3 and restart instances.

RUN userdel -r ubuntu 2>/dev/null || true; groupdel ubuntu 2>/dev/null || true; \
    groupadd -g 1000 app && \
    useradd -u 1000 -g 1000 -m -d /home/app -s /bin/bash app && \
    usermod -aG vglusers app 2>/dev/null || true; \
    mkdir -p /home/app/.config/openbox /home/app/.config/obs-studio /home/app/media && \
    touch /usr/bin/debug.log && chown app:app /usr/bin/debug.log && \
    chown root:root /usr/lib/x86_64-linux-gnu/obs-plugins/chrome-sandbox && \
    chmod 4755 /usr/lib/x86_64-linux-gnu/obs-plugins/chrome-sandbox

# bwrap (entrypoint.sh) runs as the non-root app user, which loses container
# capabilities on the uid switch, so it needs CAP_SYS_ADMIN to create its own
# user/mount namespace. bwrap refuses to run with file capabilities set
# without setuid (treats that combo as a misconfigured/CVE-prone setup), so
# setuid root is the supported way to grant it that capability at exec time.
RUN chown root:root /usr/bin/bwrap && chmod 4755 /usr/bin/bwrap

COPY --chown=app:app rc.xml /home/app/.config/openbox/rc.xml
RUN chown -R app:app /home/app

COPY xorg.conf.template /etc/X11/xorg.conf.template
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh
COPY obs-go-live-autoconfirm.sh /usr/local/bin/obs-go-live-autoconfirm.sh
RUN chmod +x /usr/local/bin/obs-go-live-autoconfirm.sh

COPY --from=plugin-builder /src/plugin/build/appliance-lockdown.so \
     /usr/lib/x86_64-linux-gnu/obs-plugins/appliance-lockdown.so
RUN chown root:root /usr/lib/x86_64-linux-gnu/obs-plugins/appliance-lockdown.so \
 && chmod 644 /usr/lib/x86_64-linux-gnu/obs-plugins/appliance-lockdown.so

# 8080 = Selkies (web client + /api/websockets), 4455 = obs-websocket
EXPOSE 8080 4455
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]