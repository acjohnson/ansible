# Spamassassin 4.0.2 docker image based on debian-forky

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
    apt install --no-install-recommends -y build-essential wget libwrap0-dev && \
    wget -q https://x.dcc-servers.net/dcc/dcc.tar.gz -O /tmp/dcc.tar.gz && \
    tar xzf /tmp/dcc.tar.gz -C /tmp && \
    cd /tmp/dcc-* && \
    ./configure --prefix=/usr --sysconfdir=/etc && \
    make -j"$(nproc)" && \
    make install && \
    cd / && \
    rm -rf /tmp/dcc-* /tmp/dcc.tar.gz && \
    apt purge -y build-essential wget libwrap0-dev && \
    apt autoremove -y && \
    mkdir -p /var/lib/spamassassin/.spamassassin && \
    mkdir -p /var/dcc && \
    chown -R debian-spamd:debian-spamd /var/lib/spamassassin && \
    chown -R debian-spamd:debian-spamd /var/dcc && \
    rm -f /etc/default/spamd

EXPOSE 783

CMD ["/etc/init.d/spamassassin", "start"]
