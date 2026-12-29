FROM public.ecr.aws/lambda/microvms:al2023-minimal

ENV PATH=/usr/local/go/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:$PATH
ENV ANDROID_HOME=/opt/android-sdk
ENV ANDROID_SDK_ROOT=/opt/android-sdk

RUN dnf -y install \
      bash findutils grep gawk sed tar gzip which ca-certificates \
      git util-linux procps-ng jq \
      python3 python3-pip nfs-utils stunnel openssl \
      gcc gcc-c++ make cmake rpm-build perl pkgconfig openssl-devel \
      java-17-amazon-corretto-headless unzip \
 && dnf clean all \
 && python3 -m pip install --no-cache-dir botocore

# Keep Go in the image for workspace builds. The agent itself is compiled on
# the deploy host so the image does not need network access at build time for
# Go modules.
RUN curl -fsSL https://go.dev/dl/go1.26.12.linux-amd64.tar.gz | tar -C /usr/local -xz \
 && go version \
 && mkdir -p /app /workspace

# EFS Utils supplies the s3files mount helper. Build it after Go is present
# because AWS-LC compiles a Rust component that uses Go during its build.
RUN curl -fsSL https://sh.rustup.rs -o /tmp/rustup.sh \
 && sh /tmp/rustup.sh -y --default-toolchain 1.94.1 --profile minimal \
 && git clone --depth 1 --branch v4.0.0 https://github.com/aws/efs-utils.git /tmp/efs-utils \
 && cd /tmp/efs-utils \
 && . /root/.cargo/env \
 && make rpm-without-system-rust \
 && rpm -ivh --nodeps /tmp/efs-utils/build/amazon-efs-utils-*.rpm \
 && (dnf -y remove gcc gcc-c++ make cmake rpm-build perl pkgconfig openssl-devel || true) \
 && dnf clean all \
 && rm -rf /tmp/efs-utils /tmp/rustup.sh /root/.cargo /root/.rustup /root/.cache \
 && (sed -i "/cargo\/env/d" /root/.profile 2>/dev/null || true)

# Android command-line tools and one x86_64 toolchain. Android builds are
# x86_64-only in the image; local ARM64 helper binaries are not provided.
ARG ANDROID_CMDLINE_TOOLS=commandlinetools-linux-11076708_latest.zip
RUN mkdir -p /opt/android-sdk/cmdline-tools \
 && curl -fsSL "https://dl.google.com/android/repository/${ANDROID_CMDLINE_TOOLS}" -o /tmp/android-cmdline.zip \
 && unzip -q /tmp/android-cmdline.zip -d /opt/android-sdk/cmdline-tools \
 && mv /opt/android-sdk/cmdline-tools/cmdline-tools /opt/android-sdk/cmdline-tools/latest \
 && yes | sdkmanager --sdk_root=/opt/android-sdk --licenses >/dev/null \
 && sdkmanager --sdk_root=/opt/android-sdk \
      "platform-tools" \
      "platforms;android-35" \
      "build-tools;35.0.0" \
 && rm -f /tmp/android-cmdline.zip \
 && yes | sdkmanager --sdk_root=/opt/android-sdk --licenses >/dev/null \
 && test -x /opt/android-sdk/platform-tools/adb \
 && test -d /opt/android-sdk/platforms/android-35 \
 && test -d /opt/android-sdk/build-tools/35.0.0

COPY agent /app/agent
RUN chmod +x /app/agent

WORKDIR /workspace
CMD ["/app/agent"]
