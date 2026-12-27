# Spamassassin 4.0.2 docker image based on debian-forky

FROM debian:forky

ENV DEBIAN_FRONTEND=noninteractive

ADD ./etc /etc

RUN apt update && \
    apt dist-upgrade -y && \
    apt install --no-install-recommends -y ca-certificates bash apt-utils sudo procps gpg gpg-agent dcc && \
    apt install \
      -y \
      --no-install-recommends \
      -o Dpkg::Options::="--force-confdef" \
      -o Dpkg::Options::="--force-confold" \
      sa-compile spamassassin spamc spamd && \
    mkdir -p /var/lib/spamassassin/.spamassassin && \
    mkdir -p /var/lib/dcc && \
    chown -R debian-spamd:debian-spamd /var/lib/spamassassin && \
    chown -R debian-spamd:debian-spamd /var/lib/dcc && \
    rm -f /etc/default/spamd

EXPOSE 783

CMD ["/etc/init.d/spamassassin", "start"]
