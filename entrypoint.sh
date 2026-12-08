#! /bin/bash

echo "Entrypoint starting."

set -Eeuo pipefail
trap "echo TRAPed signal" HUP INT QUIT TERM

# configure nginx DNS settings to match host, why must we do that nginx?
# this leads to a world of problems. ipv6 format being different, etc.
# below is a collection of hacks contributed over the years.

echo "-- resolv.conf:"
cat /etc/resolv.conf
echo "-- end resolv"

# Podman adds a "%3" to the end of the last resolver? I don't get it. Strip it out.
export RESOLVERS=$(cat /etc/resolv.conf | sed -e 's/%3//g' | awk '$1 == "nameserver" {print ($2 ~ ":")? "["$2"]": $2}' ORS=' ' | sed 's/ *$//g')
if [ "x$RESOLVERS" = "x" ]; then
    echo "Warning: unable to determine DNS resolvers for nginx" >&2
    exit 66
fi

echo "DEBUG, determined RESOLVERS from /etc/resolv.conf: '$RESOLVERS'"

conf=""
for ONE_RESOLVER in ${RESOLVERS}; do
	echo "Possible resolver: $ONE_RESOLVER"
	conf="resolver $ONE_RESOLVER; "
done

echo "Final chosen resolver: $conf"
confpath=/etc/nginx/resolvers.conf
if [ ! -e $confpath ] || [ "$conf" != "$(cat $confpath)" ]
then
    echo "Using auto-determined resolver '$conf' via '$confpath'"
    if [[ "a${DISABLE_IPV6}" == "atrue" ]]; then
      echo "Disabling IPv6 in '$confpath'"
      conf="${conf%;*} ipv6=off;"
    fi
    echo "$conf" > $confpath
else
    echo "Not using resolver config, keep existing '$confpath' -- mounted by user?"
fi

# The list of SAN (Subject Alternative Names) for which we will create a TLS certificate.
ALLDOMAINS=""

# Interceptions map, which are the hosts that will be handled by the caching part.
# It should list exactly the same hosts we have created certificates for -- if not, Docker will get TLS errors, of course.
echo -n "" > /etc/nginx/docker.intercept.map

# Some hosts/registries are always needed, but others can be configured in env var REGISTRIES
for ONEREGISTRYIN in docker.caching.proxy.internal index.docker.io registry-1.docker.io auth.docker.io ${REGISTRIES}; do
    ONEREGISTRY=$(echo ${ONEREGISTRYIN} | xargs) # Remove whitespace
    echo "Adding certificate for registry: $ONEREGISTRY"
    ALLDOMAINS="${ALLDOMAINS},DNS:${ONEREGISTRY}"
    echo "${ONEREGISTRY} 127.0.0.1:443;" >> /etc/nginx/docker.intercept.map
done

# Clean the list and generate certificates.
export ALLDOMAINS=${ALLDOMAINS:1} # remove the first comma and export
/create_ca_cert.sh # This uses ALLDOMAINS to generate the certificates.

# Target host interception. Empty by default. Used to intercept outgoing requests
# from the proxy to the registries.
echo -n "" > /etc/nginx/docker.targetHost.map

# Now handle the auth part.
echo -n "" > /etc/nginx/docker.auth.map

# Only configure auth registries if the env var contains values
if [ "$AUTH_REGISTRIES" ]; then
    # Ref: https://stackoverflow.com/a/47633817/219530
    AUTH_REGISTRIES_DELIMITER=${AUTH_REGISTRIES_DELIMITER:-" "}
    s=$AUTH_REGISTRIES$AUTH_REGISTRIES_DELIMITER
    auth_array=();
    while [[ $s ]]; do
        auth_array+=( "${s%%"$AUTH_REGISTRIES_DELIMITER"*}" );
        s=${s#*"$AUTH_REGISTRIES_DELIMITER"};
    done

    AUTH_REGISTRY_DELIMITER=${AUTH_REGISTRY_DELIMITER:-":"}

    for ONEREGISTRY in "${auth_array[@]}"; do
        s=$ONEREGISTRY$AUTH_REGISTRY_DELIMITER
        registry_array=();
        while [[ $s ]]; do
            registry_array+=( "${s%%"$AUTH_REGISTRY_DELIMITER"*}" );
            s=${s#*"$AUTH_REGISTRY_DELIMITER"};
        done
        AUTH_HOST="${registry_array[0]}"
        AUTH_USER="${registry_array[1]}"
        AUTH_PASS="${registry_array[2]}"
        AUTH_BASE64=$(echo -n ${AUTH_USER}:${AUTH_PASS} | base64 -w0 | xargs)
        echo "Adding Auth for registry '${AUTH_HOST}' with user '${AUTH_USER}'."
        echo "\"${AUTH_HOST}\" \"${AUTH_BASE64}\";" >> /etc/nginx/docker.auth.map
    done
fi

# create default config for the caching layer to listen on 443.
echo "        listen 443 ssl default_server;" > /etc/nginx/caching.layer.listen
echo "error_log  /var/log/nginx/error.log warn;" > /etc/nginx/error.log.debug.warn

# Set Docker Registry cache size, by default, 32 GB ('32g')
CACHE_MAX_SIZE=${CACHE_MAX_SIZE:-32g}

# Set cache directory location, by default, /docker_mirror_cache
CACHE_DIRECTORY=${CACHE_DIRECTORY:-/docker_mirror_cache}

# The cache directory. This can get huge. Better to use a Docker volume pointing here!
# Set to 32gb which should be enough
echo "proxy_cache_path ${CACHE_DIRECTORY} levels=1:2 max_size=${CACHE_MAX_SIZE:-15g} min_free=${CACHE_MIN_FREE:-1g} inactive=${CACHE_INACTIVE_TIME:-60d} keys_zone=cache:${CACHE_KEYS_ZONE:-15m} use_temp_path=off manager_threshold=${CACHE_MANAGER_THRESHOLD:-1000ms} manager_sleep=${CACHE_MANAGER_SLEEP:-250ms} manager_files=${CACHE_MANAGER_FILES:-100} loader_files=${CACHE_LOADER_FILES:-100} loader_threshold=${CACHE_LOADER_THRESHOLD:-200ms} loader_sleep=${CACHE_LOADER_SLEEP:-50ms};" > /etc/nginx/conf.d/cache_max_size.conf

if [[ "a${SLOW_TIER_ENABLED}" == "atrue" ]]; then
    {
        echo ""
        echo "proxy_cache_path ${SLOW_CACHE_DIRECTORY} levels=1:2 max_size=${SLOW_CACHE_MAX_SIZ:-15g} min_free=${SLOW_CACHE_MIN_FREE:-1g} inactive=${SLOW_CACHE_INACTIVE_TIME:-120d} keys_zone=slow_cache:${SLOW_CACHE_KEYS_ZONE:-150m} use_temp_path=off manager_threshold=${SLOW_CACHE_MANAGER_THRESHOLD:-1000ms} manager_sleep=${SLOW_CACHE_MANAGER_SLEEP:-250ms} manager_files=${SLOW_CACHE_MANAGER_FILES:-100} loader_files=${SLOW_CACHE_LOADER_FILES:-100} loader_threshold=${SLOW_CACHE_LOADER_THRESHOLD:-200ms} loader_sleep=${SLOW_CACHE_LOADER_SLEEP:-50ms};"
        echo ""
        echo "map \$request_uri \$cache {"
        echo "    ${SLOW_TIER_URIS%;};" | sed 's/;/  slow_cache;\n    /g'
        echo "    default cache;"
        echo "}"
        echo ""
    } >> /etc/nginx/conf.d/cache_max_size.conf; else

    {
        echo ""
        echo "map \$request_uri \$cache {"
        echo "    default cache;"
        echo "}"
        echo ""
    } >> /etc/nginx/conf.d/cache_max_size.conf;
fi

# Clear the cache directory if the free space is less than the threshold
# Get the available space in the directory
free_space=$(df -BG "${CACHE_DIRECTORY}" | awk 'NR==2 {print $4}' | tr -d 'G')

min_free=$(sed 's/g//I' <<< "${CACHE_MIN_FREE:-1g}")

# Compare available space with the threshold
if [[ ! ("${free_space}" -gt "${min_free}") ]]; then
    echo "Free space in ${CACHE_DIRECTORY} is $free_space; less than defined CACHE_MIN_FREE $min_free; attempting clean-up before starting"
    rm -rf "${CACHE_DIRECTORY:?}"/*
fi

# Set Docker Registry cache valid time, by default, 60 day ('60d')
CACHE_VALID_TIME=${CACHE_VALID_TIME:-60d}

# Set default cache valid time for 200 and 205 response.
sed -i "/# Cache all 200, 206 for 60 days default./a\        proxy_cache_valid 200 206 ${CACHE_VALID_TIME};" /etc/nginx/nginx.conf

# Manifest caching configuration. We generate config based on the environment vars.
echo -n "" >/etc/nginx/nginx.manifest.caching.config.conf

[[ "a${ENABLE_MANIFEST_CACHE}" == "atrue" ]] && [[ "a${MANIFEST_CACHE_PRIMARY_REGEX}" != "a" ]] && cat <<EOD >>/etc/nginx/nginx.manifest.caching.config.conf
    # First tier caching of manifests; configure via MANIFEST_CACHE_PRIMARY_REGEX and MANIFEST_CACHE_PRIMARY_TIME
    location ~ ^/v2/(.*)/manifests/${MANIFEST_CACHE_PRIMARY_REGEX} {
        set \$docker_proxy_request_type "manifest-primary";
        set \$cache_key \$request_method\$uri;
        proxy_cache_valid ${MANIFEST_CACHE_PRIMARY_TIME};
        include "/etc/nginx/nginx.manifest.stale.conf";
    }
EOD

[[ "a${ENABLE_MANIFEST_CACHE}" == "atrue" ]] && [[ "a${MANIFEST_CACHE_SECONDARY_REGEX}" != "a" ]] && cat <<EOD >>/etc/nginx/nginx.manifest.caching.config.conf
    # Secondary tier caching of manifests; configure via MANIFEST_CACHE_SECONDARY_REGEX and MANIFEST_CACHE_SECONDARY_TIME
    location ~ ^/v2/(.*)/manifests/${MANIFEST_CACHE_SECONDARY_REGEX} {
        set \$docker_proxy_request_type "manifest-secondary";
        set \$cache_key \$request_method\$uri;
        proxy_cache_valid ${MANIFEST_CACHE_SECONDARY_TIME};
        include "/etc/nginx/nginx.manifest.stale.conf";
    }
EOD

[[ "a${ENABLE_MANIFEST_CACHE}" == "atrue" ]] && cat <<EOD >>/etc/nginx/nginx.manifest.caching.config.conf
    # Default tier caching for manifests. Caches for ${MANIFEST_CACHE_DEFAULT_TIME} (from MANIFEST_CACHE_DEFAULT_TIME)
    location ~ ^/v2/(.*)/manifests/ {
        set \$docker_proxy_request_type "manifest-default";
        set \$cache_key \$request_method\$uri;
        proxy_cache_valid ${MANIFEST_CACHE_DEFAULT_TIME};
        include "/etc/nginx/nginx.manifest.stale.conf";
    }
EOD

[[ "a${ENABLE_MANIFEST_CACHE}" != "atrue" ]] && cat <<EOD >>/etc/nginx/nginx.manifest.caching.config.conf
    # Manifest caching is disabled. Enable it with ENABLE_MANIFEST_CACHE=true
    location ~ ^/v2/(.*)/manifests/ {
        set \$docker_proxy_request_type "manifest-default-disabled";
        set \$cache_key \$request_method\$uri;
        proxy_cache_valid 0s;
        include "/etc/nginx/nginx.manifest.stale.conf";
    }
EOD

echo -e "\nManifest caching config: ---\n"
cat /etc/nginx/nginx.manifest.caching.config.conf
echo "---"

if [[ "a${ALLOW_OWN_AUTH}" == "atrue" ]]; then
    cat << 'EOF' > /etc/nginx/conf.d/allowed_override_auth.conf
    if ($http_authorization != "") {
        # override with own authentication if provided
        set $finalAuth $http_authorization;
    }
EOF
else
    echo '' > /etc/nginx/conf.d/allowed_override_auth.conf
fi

if [[ "a${ALLOW_PUSH}" == "atrue" ]]; then
    cat <<EOF > /etc/nginx/conf.d/allowed.methods.conf
    # allow to upload big layers
    client_max_body_size 0;

    # only cache GET requests
    proxy_cache_methods GET;
EOF
elif [[ "a${ALLOW_PUSH_WITH_OWN_AUTH}" == "atrue" ]]; then
    cat << 'EOF' > /etc/nginx/conf.d/allowed.methods.conf
    # Block POST/PUT/DELETE if own authentication is not provided.
    set $combined_ha_rm "$http_authorization$request_method";
    if ($combined_ha_rm = POST) {
        return 405 "POST method is not allowed";
    }
    if ($combined_ha_rm = PUT) {
        return 405 "PUT method is not allowed";
    }
    if ($combined_ha_rm = DELETE) {
        return 405  "DELETE method is not allowed";
    }

    if ($http_authorization != "") {
        # override with own authentication if provided
        set $finalAuth $http_authorization;
    }

    # allow to upload big layers
    client_max_body_size 0;

    # only cache GET requests
    proxy_cache_methods GET;
EOF
else
    cat << 'EOF' > /etc/nginx/conf.d/allowed.methods.conf
    # Block POST/PUT/DELETE. Don't use this proxy for pushing.
    if ($request_method = POST) {
        return 405 "POST method is not allowed";
    }
    if ($request_method = PUT) {
        return 405 "PUT method is not allowed";
    }
    if ($request_method = DELETE) {
        return 405  "DELETE method is not allowed";
    }
EOF
fi

# normally use non-debug version of nginx
NGINX_BIN="/usr/sbin/nginx"

if [[ "a${DEBUG}" == "atrue" ]]; then
  if [[ ! -f /usr/bin/mitmweb ]]; then
    echo "To debug, you need the -debug version of this image, eg: :latest-debug"
    exit 3
  fi

  # in debug mode, change caching layer to listen on 444, so that mitmproxy can sit in the middle.
  echo "        listen 444 ssl default_server;" > /etc/nginx/caching.layer.listen

  echo "Starting in DEBUG MODE (mitmproxy)."  >&2
  echo "Run mitmproxy with reverse pointing to the same certs..."
  mitmweb --no-web-open-browser --set web_host=0.0.0.0 --set confdir=~/.mitmproxy-incoming \
          --set termlog_verbosity=error --set stream_large_bodies=128k --web-port 8081 \
          --set keep_host_header=true --set ssl_insecure=true \
          --mode reverse:https://127.0.0.1:444 --listen-host 0.0.0.0 \
          --listen-port 443 --certs /certs/fullchain_with_key.pem  &
  echo "Access mitmweb via http://127.0.0.1:8081/ "
fi

if [[ "a${DEBUG_HUB}" == "atrue" ]]; then
  if [[ ! -f /usr/bin/mitmweb ]]; then
    echo "To debug, you need the -debug version of this image, eg: :latest-debug"
    exit 3
  fi

  # in debug hub mode, we remap targetHost to point to mitmproxy below
  echo "\"registry-1.docker.io\" \"127.0.0.1:445\";" > /etc/nginx/docker.targetHost.map

  echo "Debugging outgoing DockerHub connections via mitmproxy on 8082."  >&2
  # this one has keep_host_header=false so we don't need to modify nginx config
  mitmweb --no-web-open-browser --set web_host=0.0.0.0 --set confdir=~/.mitmproxy-outgoing-hub \
          --set termlog_verbosity=error --set stream_large_bodies=128k --web-port 8082 \
          --set keep_host_header=false --set ssl_insecure=true \
          --mode reverse:https://registry-1.docker.io --listen-host 0.0.0.0 \
          --listen-port 445 --certs /certs/fullchain_with_key.pem  &

  echo "Warning, DockerHub outgoing debugging disables upstream SSL verification for all upstreams."  >&2
  VERIFY_SSL=false

  echo "Access mitmweb for outgoing DockerHub requests via http://127.0.0.1:8082/ "
fi

if [[ "a${DEBUG_NGINX}" == "atrue" ]]; then
  if [[ ! -f /usr/sbin/nginx-debug ]]; then
    echo "To debug, you need the -debug version of this image, eg: :latest-debug"
    exit 4
  fi

  echo "Starting in DEBUG MODE (nginx)."
  echo "error_log  /var/log/nginx/error.log debug;" > /etc/nginx/error.log.debug.warn
  # use debug binary
  NGINX_BIN="/usr/sbin/nginx-debug"
fi


# Timeout configurations
echo "" > /etc/nginx/nginx.timeouts.config.conf
cat <<EOD >>/etc/nginx/nginx.timeouts.config.conf
  # Timeouts

  # ngx_http_core_module
  keepalive_timeout  ${KEEPALIVE_TIMEOUT};
  send_timeout ${SEND_TIMEOUT};
  client_body_timeout ${CLIENT_BODY_TIMEOUT};
  client_header_timeout ${CLIENT_HEADER_TIMEOUT};

  # ngx_http_proxy_module
  proxy_read_timeout ${PROXY_READ_TIMEOUT};
  proxy_connect_timeout ${PROXY_CONNECT_TIMEOUT};
  proxy_send_timeout ${PROXY_SEND_TIMEOUT};

  # ngx_http_proxy_connect_module - external module
  proxy_connect_read_timeout ${PROXY_CONNECT_READ_TIMEOUT};
  proxy_connect_connect_timeout ${PROXY_CONNECT_CONNECT_TIMEOUT};
  proxy_connect_send_timeout ${PROXY_CONNECT_SEND_TIMEOUT};
EOD

echo -e "\nTimeout configs: ---"
cat /etc/nginx/nginx.timeouts.config.conf
echo -e "---\n"

# Request buffering
echo "" > /etc/nginx/proxy.buffering.conf
if [[ "a${PROXY_BUFFERING}" == "afalse" ]]; then
  cat << EOD > /etc/nginx/proxy.buffering.conf
  proxy_buffering off;
EOD
fi

echo -e "\nBuffering: ---"
cat /etc/nginx/proxy.buffering.conf
echo -e "---\n"

# Request buffering
echo "" > /etc/nginx/proxy.request.buffering.conf
if [[ "a${PROXY_REQUEST_BUFFERING}" == "afalse" ]]; then
  cat << EOD > /etc/nginx/proxy.request.buffering.conf
  proxy_max_temp_file_size 0;
  proxy_request_buffering off;
  proxy_http_version 1.1;
EOD
fi

echo -e "\nRequest buffering: ---"
cat /etc/nginx/proxy.request.buffering.conf
echo -e "---\n"

# force upstream to use http 1.1
echo "" > /etc/nginx/http1.1.upstream.conf
if [[ "a${FORCE_UPSTREAM_HTTP_1_1}" == "atrue" ]]; then
  cat << EOD > /etc/nginx/http1.1.upstream.conf
  proxy_http_version 1.1;
  proxy_set_header Upgrade \$http_upgrade;
  proxy_set_header Connection "upgrade";
EOD
fi

echo -e "\nConfigure upstream http version support: ---"
cat /etc/nginx/http1.1.upstream.conf
echo -e "---\n"

# Upstream SSL verification.
echo "" > /etc/nginx/docker.verify.ssl.conf
if [[ "a${VERIFY_SSL}" == "atrue" ]]; then
    cat << EOD > /etc/nginx/docker.verify.ssl.conf
    # We actually wanna be secure and avoid mitm attacks.
    # Fitting, since this whole thing is a mitm...
    # We'll accept any cert signed by a CA trusted by Mozilla (ca-certificates-bundle in alpine)
    proxy_ssl_verify on;
    proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    proxy_ssl_verify_depth 2;
EOD
    echo "Upstream SSL certificate verification enabled."
else
    echo "Upstream SSL certificate verification is DISABLED."
fi

# Set worker processes if provided
sed -i "s/worker_processes  auto;/worker_processes  ${WORKER_PROCESSES};/g" /etc/nginx/nginx.conf

echo "" > /etc/nginx/nginx.manifest.override.conf
if [[ "a${BITNAMI_DOCKERHUB_HOST_OVERRIDE}" == "atrue" && ${BITNAMI_HOST} != "" ]]; then
    cat << EOD >> /etc/nginx/nginx.manifest.override.conf
    set \$overrideHost 0;
    if (\$request_uri ~ ^/v2/bitnami/) {
        set \$overrideHost 1;
    }
    if (\$host !~* (^|\.)docker\.io$) {
        set \$overrideHost 0;
    }
    if (\$overrideHost) {
        set \$targetHost "${BITNAMI_HOST}";
    }
EOD
fi

if [[ "a${BITNAMI_LEGACY_DOCKERHUB_URI_REWRITE}" == "atrue" ]]; then
    cat << EOD >> /etc/nginx/nginx.manifest.override.conf
    set \$doRewrite 0;
    if (\$request_uri ~ ^/v2/bitnami/) {
        set \$doRewrite 1;
    }
    if (\$host !~* (^|\.)docker\.io$) {
        set \$doRewrite 0;
    }
    if (\$doRewrite) {
        rewrite ^/v2/bitnami/(.*)$ /v2/bitnamilegacy\$1 break;
    }
EOD
fi

echo -e "\nFinal resolver configuration: ---"
cat "${confpath}"
echo -e "---\n"

# Classic CWCR override, configured like the Bitnami override above.
for classic_fragment in http locations v2 manifest redirect; do
    : > "/etc/nginx/classic-cwcr.${classic_fragment}.conf"
done
if [[ "${CLASSIC_CWCR_REDIRECT:-false}" == "true" ]]; then
    case "${CLASSIC_CWCR_HOST:-}" in
        cw-k8s-infra-classic-us-west-09a.cwcr.io|cw-k8s-infra-classic-eu-south-03a.cwcr.io) ;;
        *) echo "CLASSIC_CWCR_HOST must be an approved Classic CWCR registry" >&2; exit 1 ;;
    esac
    case " ${REGISTRIES:-} " in
        *" registry.gitlab.com "*) ;;
        *) echo "Classic redirect requires registry.gitlab.com in REGISTRIES" >&2; exit 1 ;;
    esac
    if [[ "${VERIFY_SSL:-true}" != "true" ]]; then
        echo "Classic redirect requires VERIFY_SSL=true" >&2
        exit 1
    fi
    classic_repositories="${CLASSIC_CWCR_REPOSITORIES:-}"
    if [[ ! "${classic_repositories}" =~ [^[:space:]] ]]; then
        echo "CLASSIC_CWCR_REPOSITORIES must list the repositories to redirect" >&2
        exit 1
    fi
    read -r -a classic_repo_list <<< "${classic_repositories}"
    : > /etc/nginx/classic-cwcr.repositories.map
    : > /etc/nginx/classic-cwcr.scopes.map
    for classic_repository in "${classic_repo_list[@]}"; do
        if [[ ! "${classic_repository}" =~ ^[a-z0-9][a-z0-9._/-]*$ || "${classic_repository}" == *..* || "${classic_repository}" == *//* || "${classic_repository}" == */ ]]; then
            echo "Invalid Classic CWCR repository: ${classic_repository}" >&2
            exit 1
        fi
        classic_pattern="${classic_repository//./[.]}"
        classic_scope_pattern="${classic_pattern//\//(/|%2f)}"
        echo "\"~^registry[.]gitlab[.]com:/v2/${classic_pattern}/(manifests|blobs)/\" \$uri;" >> /etc/nginx/classic-cwcr.repositories.map
        echo "\"~*^repository(:|%3a)${classic_scope_pattern}(:|%3a)pull$\" 1;" >> /etc/nginx/classic-cwcr.scopes.map
    done
    classic_legacy_auth='$classic_configured_or_caller_auth'
    if [[ "${ALLOW_OWN_AUTH:-false}" == "true" || "${ALLOW_PUSH_WITH_OWN_AUTH:-false}" == "true" ]]; then
        classic_legacy_auth='$classic_caller_override_auth'
    fi
    cat > /etc/nginx/classic-cwcr.http.conf <<EOD
# Configured repository prefixes, preserving the original image paths.
map "\$host:\$uri" \$classic_cwcr_path {
    default "";
    include /etc/nginx/classic-cwcr.repositories.map;
}
map \$http_authorization \$classic_cwcr_bearer {
    default "";
    "~^Bearer " \$http_authorization;
}
# /v2/ has no repository. Dispatch the later token request by scope.
map \$arg_scope \$classic_cwcr_scope {
    default 0;
    include /etc/nginx/classic-cwcr.scopes.map;
}
map \$classic_cwcr_scope \$classic_token_host {
    default gitlab.com;
    1 ${CLASSIC_CWCR_HOST};
}
map \$classic_cwcr_scope \$classic_token_target {
    default "gitlab.com/jwt/auth?service=container_registry&scope=\$arg_scope";
    1 "${CLASSIC_CWCR_HOST}/auth/token?service=${CLASSIC_CWCR_HOST}&scope=\$arg_scope";
}
# Unmapped repositories retain the GitLab auth-host identity.
map \$classic_token_host \$classic_token_configured_auth {
    default "";
    include /etc/nginx/docker.auth.map;
}
map \$classic_token_configured_auth \$classic_configured_or_caller_auth {
    "" \$http_authorization;
    default "Basic \$classic_token_configured_auth";
}
map \$http_authorization \$classic_caller_override_auth {
    "" \$classic_configured_or_caller_auth;
    default \$http_authorization;
}
map \$classic_cwcr_scope \$classic_token_auth {
    default ${classic_legacy_auth};
    1 "";
}
map "\$classic_cwcr_path:\$upstream_status" \$classic_cwcr_challenge {
    default \$upstream_http_www_authenticate;
    "~^.+:401\$" 'Bearer realm="https://registry.gitlab.com/classic-cwcr-auth/token",service="container_registry"';
}
map \$classic_cwcr_path \$classic_cwcr_cookie {
    "" \$http_cookie;
    default "";
}
map "\$classic_cwcr_path:\$upstream_http_location" \$classic_cwcr_redirect_rejected {
    default 0;
    "~^.+:https://[a-z0-9-]+[.]cwobject[.]com/" 0;
    "~^.+:" 1;
}
map "\$classic_cwcr_path:\$request_method" \$classic_cwcr_write {
    default 0;
    "~^.+:(GET|HEAD)\$" 0;
    "~^.+:" 1;
}
EOD
    cat > /etc/nginx/classic-cwcr.locations.conf <<EOD
# Image reads keep the existing manifest/blob cache and redirect locations.
proxy_set_header Cookie \$classic_cwcr_cookie;
if (\$classic_cwcr_write) { return 405; }
error_page 420 = @classic_cwcr_ping;

location @classic_cwcr_ping {
    add_header Docker-Distribution-Api-Version registry/2.0 always;
    add_header WWW-Authenticate 'Bearer realm="https://registry.gitlab.com/classic-cwcr-auth/token",service="container_registry"' always;
    return 401;
}
location = /classic-cwcr-auth/token {
    if (\$host != registry.gitlab.com) { return 404; }
    # Containerd retries with GET; never forward password-bearing OAuth bodies.
    if (\$request_method != GET) { return 401; }
    proxy_pass https://\$classic_token_target;
    proxy_set_header Host \$classic_token_host;
    proxy_set_header Authorization \$classic_token_auth;
    proxy_set_header Cookie "";
    proxy_pass_request_body off;
    proxy_set_header Content-Length "";
    proxy_ssl_name \$classic_token_host;
    proxy_ssl_server_name on;
    proxy_ssl_verify on;
    proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    proxy_ssl_verify_depth 2;
    proxy_cache off;
}

EOD
    # Override the destination and cache namespace in the same include as Bitnami.
    cat >> /etc/nginx/nginx.manifest.override.conf <<EOD
if (\$classic_cwcr_path != "") {
    set \$targetHost "${CLASSIC_CWCR_HOST}";
    set \$finalAuth \$classic_cwcr_bearer;
    set \$cache_key "classic-cwcr-v1|${CLASSIC_CWCR_HOST}|\$host|\$request_method|\$uri\$is_args\$args";
}
EOD
    cat > /etc/nginx/classic-cwcr.manifest.conf <<'EOD'
proxy_hide_header WWW-Authenticate;
add_header WWW-Authenticate $classic_cwcr_challenge always;
EOD
    cat > /etc/nginx/classic-cwcr.redirect.conf <<'EOD'
if ($classic_cwcr_redirect_rejected) { return 502; }
proxy_set_header Cookie $classic_cwcr_cookie;
EOD
    cat > /etc/nginx/classic-cwcr.v2.conf <<'EOD'
if ($host = registry.gitlab.com) { return 420; }
EOD
fi
# End Classic CWCR override.

echo "Testing nginx config..."
${NGINX_BIN} -t

echo "Starting nginx! Have a nice day."
${NGINX_BIN} -g "daemon off;"