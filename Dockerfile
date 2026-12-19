# ================================
# Build image
# ================================
FROM swift:6.4-noble AS build

# Install OS updates
RUN export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true \
    && apt-get -q update \
    && apt-get -q dist-upgrade -y \
    && apt-get install -y libjemalloc-dev

# Set up a build area
WORKDIR /build

# First just resolve dependencies.
# This creates a cached layer that can be reused
# as long as your Package.swift/Package.resolved
# files do not change.
COPY ./Package.* ./
RUN swift package resolve \
        $([ -f ./Package.resolved ] && echo "--force-resolved-versions" || true)

# Copy entire repo into container
COPY . .

# Build the application, with optimizations, with static linking, and using jemalloc
# N.B.: The static version of jemalloc is incompatible with the static Swift runtime.
RUN swift build -c release \
        --product VaporBackend \
        --static-swift-stdlib \
        -j 2 \
        -Xlinker -ljemalloc

# Switch to the staging area
WORKDIR /staging

# Copy main executable to staging area
RUN cp "$(swift build --package-path /build -c release --show-bin-path)/VaporBackend" ./

# Copy static swift backtracer binary to staging area
RUN cp "/usr/libexec/swift/linux/swift-backtrace-static" ./

# Copy resources bundled by SPM to staging area
RUN find -L "$(swift build --package-path /build -c release --show-bin-path)/" -regex '.*\.resources$' -exec cp -Ra {} ./ \;

# Copy any resources from the public directory and views directory if the directories exist
# Ensure that by default, neither the directory nor any of its contents are writable.
RUN [ -d /build/Public ] && { mv /build/Public ./Public && chmod -R a-w ./Public; } || true
RUN [ -d /build/Resources ] && { mv /build/Resources ./Resources && chmod -R a-w ./Resources; } || true

# ================================
# Run image
# ================================
FROM ubuntu:noble


# Make sure all system packages are up to date, and install only essential packages.
RUN export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true NONINTERACTIVE=1 \
    && apt-get -q update \
    && apt-get -q dist-upgrade -y \
    && apt-get -q install -y \
      libjemalloc2 \
      ca-certificates \
      tzdata \
      curl \
# If your app or its dependencies import FoundationNetworking, also install `libcurl4`.
      # libcurl4 \
# If your app or its dependencies import FoundationXML, also install `libxml2`.
      # libxml2 \
# ImageMagick Dependencies
      libfontconfig1 \
    libfreetype6 \
    libfribidi0 \
    libjpeg-turbo8 \
    libpng16-16t64 \
    libtiff6 \
    libwebp7 \
    libheif1 \
		libharfbuzz0b \
    libde265-0 \
    libx11-6 \
    libxext6 \
    libxrender1 \
    libxcb1 \
    libxau6 \
    libxdmcp6 \
    liblcms2-2 \
    libxml2 \
    zlib1g  \
    && rm -r /var/lib/apt/lists/*
    # Install runtime deps

# Download portable ImageMagick 7 and extract ImageMagick AppImage
RUN curl -L https://github.com/ImageMagick/ImageMagick/releases/download/7.1.2-27/ImageMagick-7.1.2-27-gcc-x86_64.AppImage -o /tmp/magick \
    && chmod +x /tmp/magick \
    && /tmp/magick --appimage-extract \
    && mv squashfs-root /opt/imagemagick \
    && ln -s /opt/imagemagick/usr/bin/magick /usr/local/bin/magick \
    && rm /tmp/magick
    
# Copy custom CA certificate
COPY --from=build /build/do-ca-certificate.crt /usr/local/share/ca-certificates/do-ca-certificate.crt

# Register the certificate
RUN update-ca-certificates

# Create a vapor user and group with /app as its home directory
RUN useradd --user-group --create-home --system --skel /dev/null --home-dir /app vapor

# Switch to the new home directory
WORKDIR /app

# Copy built executable and any staged resources from builder
COPY --from=build --chown=vapor:vapor /staging /app

# Provide configuration needed by the built-in crash reporter and some sensible default behaviors.
ENV SWIFT_BACKTRACE=enable=yes,sanitize=yes,threads=all,images=all,interactive=no,swift-backtrace=./swift-backtrace-static

# Ensure all further commands run as the vapor user
USER vapor:vapor

EXPOSE 443

# Start the Vapor service when the image is run, default to listening on 443 in production environment
ENTRYPOINT ["./VaporBackend"]
CMD ["serve", "--env", "production", "--hostname", "0.0.0.0", "--port", "443"]
