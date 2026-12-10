#!/usr/bin/env bash

set -e -o noglob

if [ -z "$1" ]; then
    echo "Command not provided"
    exit 1
else
    command=$1
fi

if [ -z "$2" ]; then
    echo "::notice::No extensions to $command. Skipping RayCLI."
    exit 0
else
    IFS=$',' read -r -a paths <<< "$2"
fi

# The access token comes from the environment, not from an argument (arguments show up in the
# process list), and is not exported: only the ray commands that need it get it, see
# run_ray_validate and ray_build_or_publish.
access_token=${INPUT_ACCESS_TOKEN:-}
unset INPUT_ACCESS_TOKEN

if [ ! -z "$3" ]; then
    extension_schema=$3
else
    extension_schema="https://www.raycast.com/schemas/extension.json"
fi

if [ ! -z "$4" ]; then
    SAVEIFS=$IFS
    IFS=$'\n'
    allow_owners_only_for_extensions=($4)
    IFS=$SAVEIFS
fi

if [ ! -z "$5" ]; then
    npmrc_path=$5
fi

if [ ! -z "$6" ]; then
    raycast_api_alpha_npm_token=$6
fi

# A publish can be split over two jobs. The "build" stage installs, validates and builds the
# extensions into prebuilt_dir, without the access token. The "publish" stage publishes what is in
# prebuilt_dir, without installing dependencies or building. Without a stage, one job does both.
stage=${INPUT_STAGE:-}
prebuilt_dir=${INPUT_PREBUILT_DIR:-}
case $stage in
    "")
    ;;

    build)
    access_token=""
    ;;

    publish)
    if [ "$command" != "publish" ]; then
        echo "::error::The publish stage only runs the publish command"
        exit 1
    fi
    ;;

    *)
    echo "Unsupported stage. '' | 'build' | 'publish'"
    exit 1
    ;;
esac
if [ -n "$stage" ] && [ -z "$prebuilt_dir" ]; then
    echo "::error::The $stage stage needs a prebuilt directory"
    exit 1
fi

# Prints the Store API URL of an organization, or fails for a handle that can't be one.
function organization_api_url() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
    echo "${RAY_APIURL:-https://www.raycast.com}/api/v1/organizations/$1"
}

# Tells whether the Store returns an organization to a request without an access token.
# Anything else (not found, a network error, an unexpected handle) counts as "no".
function can_look_up_organization_without_token() {
    local url
    url=$(organization_api_url "$1") || return 1
    curl --silent --fail --output /dev/null --max-time 10 "$url"
}

# Runs ray validate. It runs tools from the extension's own node_modules, so it gets the access
# token only when it needs it: to look up the owner of an extension that is being published,
# when the Store does not return that organization without a token (a private organization).
function run_ray_validate() {
    local owner
    owner=$(jq -r '.owner | values' package.json)
    if [ "$command" == "publish" ] && [ -n "$access_token" ] && [ -n "$owner" ] && ! can_look_up_organization_without_token "$owner"; then
        RAY_TOKEN=$access_token $ray_validate
    else
        $ray_validate
    fi
}

# Runs ray build or ray publish. Only publishing needs the access token.
function ray_build_or_publish() {
    if [ "$stage" == "build" ] && [ "$command" == "publish" ]; then
        build_for_publish
    elif [ "$command" == "publish" ] && [ -n "$access_token" ]; then
        RAY_TOKEN=$access_token $ray_build_publish
    else
        $ray_build_publish
    fi
}

function ray_command_from_string() {
    case $1 in
        build)
        ray_command="build -e dist"
        ray_validate_options="--skip-owner"
        ;;

        publish)
        ray_command="publish --skip-validation --skip-notify-raycast"
        ray_validate_options=""
        ;;

        *)
        echo "Unsupported command. 'build' | 'publish'"
        return 1
        ;;
    esac
}
ray_command_from_string $command

# The build stage has no access token to look up the owner of an extension in a private
# organization. The publish stage looks it up instead, see check_owner.
if [ "$stage" == "build" ]; then
    ray_validate_options="--skip-owner"
fi

# Builds the extension the way ray publish does, into prebuilt_dir for the publish stage. It builds
# into ./<name> first, as ray publish does, so the source maps hold the same relative paths.
function build_for_publish() {
    local name
    name=$(jq -r '.name' package.json)
    ray build -e dist -o "./$name" --non-interactive --emoji --exit-on-error || return 1
    mkdir -p "$prebuilt_dir"
    rm -rf "$prebuilt_dir/$extension_folder"
    mv "./$name" "$prebuilt_dir/$extension_folder"
}

# Checks that the owner of the extension exists, as ray validate does before a publish in one job.
function check_owner() {
    local owner url
    owner=$(jq -r '.owner | values' package.json)
    if [ -z "$owner" ]; then
        return 0
    fi
    # The token goes to curl through its standard input, which, unlike arguments, isn't visible
    # in the process list.
    if ! url=$(organization_api_url "$owner") ||
        ! curl --silent --fail --output /dev/null --max-time 10 --config - "$url" <<< "header = \"Authorization: Bearer $access_token\""; then
        echo "Could not find the organization '$owner', the owner of $extension_folder"
        return 1
    fi
}

# Publishes what the build stage built for this extension. Nothing is installed or built here.
function publish_prebuilt() {
    if [ ! -f "$prebuilt_dir/$extension_folder/package.json" ]; then
        echo "The build stage did not build $extension_folder"
        return 1
    fi
    check_owner || return 1
    RAY_TOKEN=$access_token $ray_build_publish --prebuilt "$prebuilt_dir/$extension_folder"
}

printf "🤖 %d extensions found\n" "${#paths[@]}"
printf '%s\n' "${paths[@]}"

starting_dir=$PWD
ray_validate="ray validate $ray_validate_options -s $extension_schema --non-interactive --emoji --exit-on-error"
ray_build_publish="ray $ray_command --non-interactive --emoji --exit-on-error"
ray_ci_log_file="/tmp/raycast/ray_cli.log"

mkdir -p $(dirname $ray_ci_log_file)
touch $ray_ci_log_file

last_exit_code=0
exit_code=$last_exit_code

declare -a 'store_urls'

for dir in "${paths[@]}" ; do
    extension_folder=`basename $dir`
    printf "\nEntering $dir\n"
    cd "$dir"

    ### Precheck package-lock existance for more readable errors
    if [ ! -f "./package-lock.json" ]; then
        echo "::error::Missing package-lock.json for $extension_folder"
        exit_code=1
        continue
    fi

    if [ -f "./yarn.lock" ]; then
        echo "::error::Remove yarn.lock for $extension_folder"
        exit_code=1
        continue
    fi

    git status -s

    ### Prevent 'owner' in package.json if needed
    if [ ! -z "${allow_owners_only_for_extensions}" ]; then
        if !(printf '%s\n' "${allow_owners_only_for_extensions[@]}" | grep -xq "$extension_folder"); then
            has_owner=$(jq 'has("owner")' package.json)
            if [ "$has_owner" == "true" ]; then
                echo "::error::We are restricting public organisation extensions for the moment. Ping \`@0xdhrv\` on Slack to discuss it. ($extension_folder)"
                exit_code=1
                continue
            fi
        else
            printf "Skipping 'owner' check for $extension_folder\n"
        fi
    fi

    if [ "$stage" == "publish" ]; then
        ### Publish what the build stage built
        set +e
        publish_prebuilt 2>&1 | tee $ray_ci_log_file ; test ${PIPESTATUS[0]} -eq 0
        last_exit_code=${?}
        set -e
    else
        ### Create .npmrc if needed
        cleanup_npmrc=false
        if [ ! -z "$npmrc_path" ]; then
            echo "Using npmrc from $npmrc_path"
            cp $npmrc_path .npmrc
            cleanup_npmrc=true
        else
            api_version=$(jq '.dependencies."@raycast/api"' package.json)
            if [[ "$api_version" == *"alpha"* ]]; then
                if [ -z "$raycast_api_alpha_npm_token" ]; then
                    echo "::error::Alpha version of @raycast/api used without raycast_api_alpha_npm_token parameter"
                    exit_code=1
                    continue
                else
                    echo "Generating .npmrc for alpha version of @raycast/api"
                    echo "//npm.pkg.github.com/:_authToken=$raycast_api_alpha_npm_token" > .npmrc
                    echo "@raycast:registry=https://npm.pkg.github.com" >> .npmrc
                    echo "legacy-peer-deps=true" >> .npmrc
                    cleanup_npmrc=true
                fi
            fi
        fi

        # npm ci doesn't allow us to silence output properly
        # run it silently first and if it fails run it without silencing
        # --ignore-scripts: install scripts of the extension and its dependencies must not run here
        set +e
        npm ci --ignore-scripts --silent
        last_exit_code=${?}
        set -e

        if [ $last_exit_code -ne 0 ]; then
            echo "::error::Npm ci failed for $extension_folder"
            set +e
            npm ci --ignore-scripts
            set -e
            exit_code=1
            continue
        fi

        ### Cleanup `.npmrc`
        if [ "$cleanup_npmrc" = true ] ; then
            rm .npmrc
        fi

        ### Validate
        set +e
        run_ray_validate 2>&1 | tee $ray_ci_log_file ; test ${PIPESTATUS[0]} -eq 0
        last_exit_code=${?}
        set -e
        if [ $last_exit_code -eq 0 ]; then
            set +e
            ray_build_or_publish 2>&1 | tee $ray_ci_log_file ; test ${PIPESTATUS[0]} -eq 0
            last_exit_code=${?}
            set -e
        fi
    fi

    #cleanup npm
    rm -rf ./node_modules

    if [ $exit_code -eq 0 ]; then
        exit_code=$last_exit_code
    fi
    if [ $last_exit_code -ne 0 ]; then
        error_message=`cat $ray_ci_log_file | tail -1`
        echo "::error title=$command failed for $extension_folder::$error_message"
    else
        # The build stage only builds. The publish stage reports what it published.
        if [ "$command" == "publish" ] && [ "$stage" != "build" ]; then
            author=`cat package.json | jq -r '.author | values'`
            owner=`cat package.json | jq -r '.owner | values'`
            name=`cat package.json | jq -r '.name | values'`
            if [ ! -z "$owner" ]
            then
                store_path="$owner/$name"
            else
                store_path="$author/$name"
            fi
            store_url="https://raycast.com/$store_path"
            store_urls+=("$store_url")
        fi
    fi
    cd $starting_dir
done

# encode multiline output for github actions
{
    echo 'store_urls<<EOF'
    for url in "${store_urls[@]}"; do
        echo "$url"
    done
    echo EOF
} >> "$GITHUB_OUTPUT"

exit $exit_code
