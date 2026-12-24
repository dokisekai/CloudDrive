FROM alpine:3.22
RUN apk add --no-cache unfs3 && mkdir /fixture && chmod 0777 /fixture && printf '/fixture 0.0.0.0/0(rw,root_squash,insecure)\n' >/etc/exports
CMD ["unfsd","-d","-t","-p","-n","2049","-m","2049","-e","/etc/exports"]
