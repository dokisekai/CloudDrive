FROM alpine:3.22
RUN apk add --no-cache samba samba-client && adduser -D -H fixture && mkdir -p /fixture && chown fixture:fixture /fixture && printf 'fixturepass\nfixturepass\n' | smbpasswd -a -s fixture
COPY samba.conf /etc/samba/clouddrive-test.conf
CMD ["smbd","--foreground","--no-process-group","--configfile=/etc/samba/clouddrive-test.conf"]
