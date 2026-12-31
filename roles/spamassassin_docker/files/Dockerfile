# Spamassassin 4.0.3 docker image based on debian-forky

FROM debian:forky

ENV DEBIAN_FRONTEND=noninteractive

ADD ./etc /etc

RUN apt update && \
    apt dist-upgrade -y && \
    apt install --no-install-recommends -y ca-certificates bash apt-utils sudo procps gpg gpg-agent && \
    apt install \
      -y \
      --no-install-recommends \
      -o Dpkg::Options::="--force-confdef" \
      -o Dpkg::Options::="--force-confold" \
      sa-compile spamassassin spamc spamd && \
    apt install --no-install-recommends -y build-essential wget libwrap0-dev ncompress && \
    wget -q https://www.dcc-servers.net/dcc/source/dcc.tar.Z -O /tmp/dcc.tar.Z && \
    tar xZf /tmp/dcc.tar.Z -C /tmp && \
    cd /tmp/dcc-* && \
    ./configure --with-uid=debian-spamd --homedir=/var/dcc && \
    make -j"$(nproc)" && \
    make install && \
    mkdir -p /usr/local/libexec && \
    cp /var/dcc/libexec/dccifd /usr/local/libexec/dccifd && \
    cd / && \
    rm -rf /tmp/dcc-* /tmp/dcc.tar.Z && \
    apt purge -y build-essential wget libwrap0-dev ncompress && \
    apt autoremove -y && \
    mkdir -p /var/lib/spamassassin/.spamassassin && \
    mkdir -p /var/dcc && \
    chown -R debian-spamd:debian-spamd /var/lib/spamassassin && \
    chown -R debian-spamd:debian-spamd /var/dcc && \
    usermod -U debian-spamd && \
    rm -f /etc/default/spamd

EXPOSE 783

CMD ["/bin/sh", "-c", "mkdir -p /var/run/dcc ; chown 996:996 /var/run/dcc ; touch /var/dcc/map ; chown 996:996 /var/dcc/map ; chmod 600 /var/dcc/map ; rm -f /var/dcc/dccifd ; runuser -u debian-spamd -- /usr/local/libexec/dccifd ; sleep 1 ; exec /etc/init.d/spamassassin start"]
