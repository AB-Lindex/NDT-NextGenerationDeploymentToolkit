invoke-webRequest -uri https://letsencrypt.org/ -UseBasicParsing | select-Object StatusCode, StatusDescription
