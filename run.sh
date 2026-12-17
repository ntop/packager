#!/bin/bash

MAIL_FROM=""
MAIL_TO=""
DISCORD_WEBHOOK=""
SUMMARY_DISCORD_WEBHOOK=""
RELEASE=""  # e.g., rockylinux8, rockylinux9, rockylinux10, debianbullseye, debianbookworm, debiantrixie, ubuntu22, ubuntu24, ubuntu26
PACKAGE="" # e.g., cento, n2disk, nprobe, ntopng, nedge, nscrub, ntap, pfring

DOCKER="sudo docker"
TAG="development"
STABLE_SUFFIX=""
PRINT_VERSION=0
VERBOSE=0
STOP_ON_FAILURE=0

# Paths of the license files on the host to be mounted in each container for testing the license.
# Packages with no entry here will be skipped.
declare -A LICENSE_FILES=(
    [ntopng]="/etc/ntopng.license"
    [nprobe]="/etc/nprobe.license"
    [cento]="/etc/cento.license"
    [n2disk]="/etc/n2disk.license"
    [nscrub]="/etc/nscrub.license"
    [nedge]="/etc/nedge.license"
)

# License Manager client certificate
LICENSE_MGR_CERT="/etc/licensemgr.bin"

# Import functions to send out alerts
source utils/alerts.sh

function usage {
    echo "Usage: run.sh [--cleanup] | [-m=stable] [-f=<mail from>] [-t=<mail to>] [-d=<discord webhook>] [-s=<discord webhook>] [-r=<release>] [-p=<package>] [-x]"
    echo ""
    echo "-m=<branch>                        : Select branch."
    echo "                                     Available branches: dev (default), stable."
    echo "-r|--release=<release>             : Build for a specific release. Optional, all releases are built when not specified."
    echo "                                     Available releases: rockylinux8, rockylinux9, rockylinux10, debianbullseye (11), debianbookworm (12), debiantrixie (13), ubuntu22, ubuntu24, ubuntu26."
    echo "-p|--package=<package>             : Build a specific package. Optional, all packages are built when not specified."
    echo "                                     Available packages: cento, n2disk, nprobe, ntopng, nedge, nscrub, ntap, pfring."
    echo "-d|--discord-webhook=<url>         : Discord webhook used for per-test and overall result alerts."
    echo "-s|--discord-summary-webhook=<url> : Secondary Discord webhook for summary message (on failures only)."
    echo "-c|--cleanup                       : Clear all docker images and containers (of all runs, not only the ones created by run.sh)"
    echo "-V|--print-version                 : Skip all tests; just builds each image and prints \`--version\` (incl. system ID)"
    echo "                                     via --net=host, so the system ID matches the host's"
    echo "-v|--verbose                       : Print build/test output to the console (in addition to log files)"
    echo "-x|--stop-on-failure               : Stop tests on failure. Keep the failed container to log into it (run --cleanup when done)"
    echo ""
    echo "This tool will build some empty docker containers where ntop packages"
    echo "will be installed. This tool will make some tests and report"
    echo "results via email, thus it is necessary to set -f and -t."
    exit 0
}

# Remove containers and images created by this run instance only (identified by RUN_LABEL),
# so that runs executed in parallel (e.g. dev and stable with make -j) do not interfere
function cleanup {
    CONT=$(${DOCKER} ps -a -q --filter "label=${RUN_LABEL}" | xargs)
    if [[ $CONT ]]; then
        echo "Cleaning up containers: ${CONT}"
        ${DOCKER} rm -f ${CONT}
    fi

    IMGS=$(${DOCKER} images -q --filter "label=${RUN_LABEL}" | sort -u | xargs)
    if [[ $IMGS ]]; then
        echo "Cleaning up images: ${IMGS}"
        ${DOCKER} rmi -f ${IMGS}
    fi

    # Remove dangling images (e.g. previous versions of the upstream OS images) and the unused
    # build cache; images and cache in use by other runs are not removed
    ${DOCKER} image prune -f > /dev/null
    ${DOCKER} builder prune -f > /dev/null
}

# Remove all containers and images (including those not created by this script)
function cleanup_all {
    \rm -f *~ &> /dev/null

    CONT=$(${DOCKER} ps -a -q | xargs)
    if [[ $CONT ]]; then
        echo "Cleaning up containers: ${CONT}"
        ${DOCKER} rm -f ${CONT}
    fi

    #IMGS=$(${DOCKER} images -q --filter "dangling=true" | xargs)
    IMGS=$(${DOCKER} images -q | xargs)
    if [[ $IMGS ]]; then
        echo "Cleaning up images: ${IMGS}"
        ${DOCKER} rmi -f ${IMGS}
    fi

    # Purge /var/lib/docker/overlay2/
    ${DOCKER} system prune -a -f
}

# Run a command and save output to log file
# when VERBOSE is enabled output is also printed to the console
function run_cmd_logged {
    local logfile="$1"
    shift

    if [ "$VERBOSE" -eq 1 ]; then
        "$@" 2>&1 | tee "${logfile}"
        return ${PIPESTATUS[0]}
    else
        "$@" &> "${logfile}"
        return $?
    fi
}

# Called on test failure
# The failed container is kept and the script exits without cleanup so that the user can log into it and reproduce the issue
# Usage: stop_on_failure build <image> <dockerfile> | run [<docker run options>]
function stop_on_failure {
    local phase="$1"
    local opts="$2"

    if [ "$STOP_ON_FAILURE" -eq 0 ]; then
        return
    fi

    echo "Stopping on first failure (containers and images are not removed, run ./run.sh --cleanup when done)"

    if [ "$phase" = "build" ]; then
        local img="$2"
        local dockerfile="$3"
        echo "Image ${img} failed to build, see ${OUT}/${img}${STABLE_SUFFIX}.log"
        echo "Reproduce with: ${DOCKER} build -t ${img} -f ${dockerfile} ."
    else
        local cont=$(${DOCKER} ps -lq --filter "label=${RUN_LABEL}")
        if [ -n "$cont" ] && ${DOCKER} commit ${cont} ${IMG}-failed > /dev/null; then
            echo "Failed container: ${cont} (show output with: ${DOCKER} logs ${cont})"
            echo "Log into the failed container state with: ${DOCKER} run --rm -it ${opts} --entrypoint /bin/bash ${IMG}-failed"
        fi
        echo "Log into a clean container with: ${DOCKER} run --rm -it ${opts} --entrypoint /bin/bash ${IMG}"
    fi

    exit 1
}

# Build a docker image (with retries), reporting an INSTALLATION failure if it does not build
# The image is labeled with RUN_LABEL so that cleanup only removes images (and the containers
# instantiated from them, which inherit the label) created by this run
# Usage: build_image <image> <dockerfile> [<extra docker build options>]
function build_image {
    local img="$1"
    local dockerfile="$2"
    local opts="$3"
    local logfile="${OUT}/${img}${STABLE_SUFFIX}.log"

    # docker buildx: use plain output to get readable logs
    if [ -z "${BUILD_PROGRESS_OPT+x}" ]; then
        if ${DOCKER} buildx version &> /dev/null; then
            BUILD_PROGRESS_OPT="--progress=plain"
        else
            BUILD_PROGRESS_OPT=""
        fi
    fi
    opts="${BUILD_PROGRESS_OPT} ${opts}"

    MAX_ATTEMPTS=2
    attempt=1
    while [ $attempt -le $MAX_ATTEMPTS ]
    do
        echo "Running ${DOCKER} build --no-cache ${opts} -t ${img} -f ${dockerfile} ."

        run_cmd_logged "${logfile}" ${DOCKER} build --no-cache ${opts} --label "${RUN_LABEL}" -t ${img} -f ${dockerfile} .

        if [ $? == 0 ]; then return 0; fi

        let attempt=attempt+1
        echo -e "Attempt #$attempt.."
    done

    echo "FAIL Failed ${DOCKER} build -t ${img} -f ${dockerfile} . [see ${logfile} for more details]"
    let INSTALLATION_FAILURES=INSTALLATION_FAILURES+1
    INSTALLATION_FAILED_IMAGES="${img} ${INSTALLATION_FAILED_IMAGES}"
    # Sending mail with log
    if [[ ! -s ${logfile} ]]; then
        echo "No log output during the BUILD phase" > "${logfile}"
    fi
    sendError "Packages INSTALLATION failed on ${img} ${TAG}" "" "${logfile}" "2"
    stop_on_failure build ${img} ${dockerfile}

    return 1
}

#############

for i in "$@"
do
    case $i in
        -m=*|--mode=*)
            if [ "${i#*=}" == "stable" ]; then
                STABLE_SUFFIX="-stable"
                TAG="stable"
            fi
            ;;

        -f=*|--mail-from=*)
            MAIL_FROM="${i#*=}"
            ;;

        -t=*|--mail-to=*)
            MAIL_TO="${i#*=}"
            ;;

        -d=*|--discord-webhook=*)
            DISCORD_WEBHOOK="${i#*=}"
            ;;

        -s=*|--summary-webhook=*)
            SUMMARY_DISCORD_WEBHOOK="${i#*=}"
            ;;

        -r=*|--release=*)
            RELEASE="${i#*=}"
            ;;

        -p=*|--package=*)
            PACKAGE="${i#*=}"
            ;;

        -c|--cleanup)
            cleanup_all
            exit 0
            ;;

        -V|--print-version)
            PRINT_VERSION=1
            ;;

        -v|--verbose)
            VERBOSE=1
            ;;

        -x|--stop-on-failure)
            STOP_ON_FAILURE=1
            ;;

        -h|--help)
            usage
            exit 0
            ;;

        *)
            # unknown option
            ;;
    esac
done

if [ -z "$MAIL_FROM" ] || [ -z "$MAIL_TO" ] ; then
    echo "Warning: please specify -f=<from> -t=<to> to send alerts by mail"
fi

if [ -z "$DISCORD_WEBHOOK" ] ; then
    echo "Warning: please specify -d=<discord webhook url> to send alerts to Discord"
fi

# Label applied to all images built by this run instance (dev and stable runs can be executed in parallel)
RUN_LABEL="org.ntop.packager.tag=${TAG}"

OUT="out-${TAG}"
/bin/rm -rf ${OUT}
mkdir -p ${OUT}/generic

# Producing Dockerfile(s)

# Ubuntu
sed -e "s:VERSION:22.04:g" -e "s:STABLE:${STABLE_SUFFIX}:g" docker/Dockerfile.ubuntu.seed > ${OUT}/generic/Dockerfile.ubuntu22
sed -e "s:VERSION:24.04:g" -e "s:STABLE:${STABLE_SUFFIX}:g" docker/Dockerfile.ubuntu.seed > ${OUT}/generic/Dockerfile.ubuntu24
sed -e "s:VERSION:26.04:g" -e "s:STABLE:${STABLE_SUFFIX}:g" docker/Dockerfile.ubuntu.seed > ${OUT}/generic/Dockerfile.ubuntu26

# Debian
#sed -e "s:VERSION:bullseye:g" -e "s:ARCHIVE_REPO::g" -e "s:STABLE:${STABLE_SUFFIX}:g" docker/Dockerfile.debian.seed > ${OUT}/generic/Dockerfile.debianbullseye
sed -e "s:VERSION:bookworm:g" -e "s:ARCHIVE_REPO:#:g" -e "s:STABLE:${STABLE_SUFFIX}:g" docker/Dockerfile.debian.seed > ${OUT}/generic/Dockerfile.debianbookworm
sed -e "s:VERSION:trixie:g"   -e "s:ARCHIVE_REPO:#:g" -e "s:STABLE:${STABLE_SUFFIX}:g" docker/Dockerfile.debian.seed > ${OUT}/generic/Dockerfile.debiantrixie

# Rocky Linux
sed -e "s:DISTRIBUTION:rockylinux:g" -e "s:MAJORVERSION:8:g"  -e "s:VERSION:8:g"  -e "s:STABLE:${STABLE_SUFFIX}:g" -e "s:POWERTOOLS:powertools:g" docker/Dockerfile.rockylinux.seed > ${OUT}/generic/Dockerfile.rockylinux8
sed -e "s:DISTRIBUTION:rockylinux:g" -e "s:MAJORVERSION:9:g"  -e "s:VERSION:9:g"  -e "s:STABLE:${STABLE_SUFFIX}:g" -e "s:POWERTOOLS:crb:g" docker/Dockerfile.rockylinux.seed > ${OUT}/generic/Dockerfile.rockylinux9
sed -e "s:DISTRIBUTION:rockylinux/rockylinux:g" -e "s:MAJORVERSION:10:g" -e "s:VERSION:10.0:g" -e "s:STABLE:${STABLE_SUFFIX}:g" -e "s:POWERTOOLS:crb:g" docker/Dockerfile.rockylinux.seed > ${OUT}/generic/Dockerfile.rockylinux10

INSTALLATION_FAILURES=0
INSTALLATION_FAILED_IMAGES=""

FUNCTIONAL_FAILURES=0
FUNCTIONAL_FAILED_IMAGES=""

VERSION_FAILURES=0
VERSION_FAILED_IMAGES=""

LICENSE_FAILURES=0
LICENSE_FAILED_IMAGES=""

LICENSE_MGR_FAILURES=0
LICENSE_MGR_FAILED_IMAGES=""

PCAP_FAILURES=0
PCAP_FAILED_IMAGES=""

PCAP_LICENSE_MGR_FAILURES=0
PCAP_LICENSE_MGR_FAILED_IMAGES=""

IMAGES=""
TESTS_RUN=0

# Cleanup containers/images left by a previous run of this instance
cleanup

# ########################################################################################################################
# Build and test docker images for each supported distro and for each softare product so to test everything independently
# ########################################################################################################################

for DOCKERFILE_GENERIC in ${OUT}/generic/Dockerfile.*; do
    DOCKERFILE_RELEASE="${DOCKERFILE_GENERIC##*.}"

    # Base image with the OS setup and the ntop repository (everything above the "# PACKAGE LAYERS" marker
    # in the seed), shared by all package images of this release. It is built lazily, only when at least
    # one package of this release is going to be tested.
    BASE_IMG="${DOCKERFILE_RELEASE}.${TAG}.base"
    BASE_DOCKERFILE=${OUT}/Dockerfile.${BASE_IMG}
    BASE_STATUS="" # "", "ok" or "failed"

    for ENTRYPOINT in entrypoints/*.sh; do
        ENTRYPOINT_SH=`basename ${ENTRYPOINT}`
        PACKAGES_LIST=`cat $ENTRYPOINT | grep TEST_PACKAGES | cut -d ':' -f 2 | xargs`

        IMG="${DOCKERFILE_RELEASE}.${TAG}.${PACKAGES_LIST// /.}"
        DOCKERFILE=${OUT}/Dockerfile.${IMG}

        # #################################################################################################################
        # INSTALLATION TEST
        # #################################################################################################################

        if [[ "${IMG}" =~ "ubuntu26.stable".* ]]; then
            # Skip Ubuntu 26 for stable packages for the time being
            continue
        fi

        if [[ "${IMG}" =~ "debianbullseye.".*"ntap".* ]] ||
           [[ "${IMG}" =~ "rockylinux.".*"ntap".* ]]; then
            # Skip ntap for distrubutions with no package
            continue
        fi

        if [[ "${IMG}" =~ "rockylinux".*".n2disk".* ]]; then
            # Skip n2disk on RH as it attempts to install kernel-related stuff which is not supported on docker
            continue
        fi

        if [ "$IMG" = "seed" ]; then
            continue
        fi

        #if [ "$PACKAGES_LIST" = "nedge" ] && [[ ${IMG} != ubuntu24.* ]] && [[ ${IMG} != ubuntu26.development.* ]]; then
        if [ "$PACKAGES_LIST" = "nedge" ] && [[ ${IMG} != ubuntu24.* ]]; then
	    # nedge is supported on Ubuntu 20, 24 only
            continue
        fi

        if [ ! -z "${RELEASE}" ]; then
            if [ "x${RELEASE}" != "x${DOCKERFILE_RELEASE}" ]; then
                # A specific release has been requested, skip releases that are not matching
                continue
            fi
        fi

        if [ ! -z "${PACKAGE}" ]; then
            if [ "x${PACKAGE}" != "x${PACKAGES_LIST}" ]; then
                # A specific package has been requested, skip releases that are not matching
                continue
            fi
        fi

        let TESTS_RUN=TESTS_RUN+1

        if [ -z "$BASE_STATUS" ]; then
            echo "Preparing base docker image ${BASE_IMG}"

            sed -e '/^# PACKAGE LAYERS/,$d' ${DOCKERFILE_GENERIC} > ${BASE_DOCKERFILE}

            # --pull: always use the latest upstream OS image (they are not removed by cleanup)
            if build_image ${BASE_IMG} ${BASE_DOCKERFILE} --pull; then
                BASE_STATUS="ok"
            else
                BASE_STATUS="failed"
            fi
        fi

        if [ "$BASE_STATUS" = "failed" ]; then
            echo "SKIPPED ${IMG} (base image ${BASE_IMG} failed to build)"
            continue
        fi

        echo "Preparing docker image ${IMG} [packages: $PACKAGES_LIST] [entrypoint: $ENTRYPOINT]"

        echo "FROM ${BASE_IMG}" > ${DOCKERFILE}
        sed -e '1,/^# PACKAGE LAYERS/d' \
            -e "s:PACKAGES_LIST:${PACKAGES_LIST}:g" \
            -e "s:ENTRYPOINT_PATH:${ENTRYPOINT}:g" \
            -e "s:ENTRYPOINT_SH:${ENTRYPOINT_SH}:g" \
            ${DOCKERFILE_GENERIC} >> ${DOCKERFILE}

        # Command to rebuild this image from scratch, printed in the "Reproduce with" hints
        REPRO_BUILD="${DOCKER} build -t ${BASE_IMG} -f ${BASE_DOCKERFILE} . && ${DOCKER} build -t ${IMG} -f ${DOCKERFILE} ."

        if ! build_image ${IMG} ${DOCKERFILE}; then
            continue
        else
            IMAGES="${IMAGES} ${IMG}"

            if [ "$PRINT_VERSION" -eq 1 ]; then
                # #################################################################################################################
                # PRINT VERSION: just print --version (version, system ID, etc.) and skip tests.
                # Use --net=host so the system ID matches the host system ID.
                # #################################################################################################################

                echo "--- ${IMG} ---"
                ${DOCKER} run --net=host --rm ${IMG} print-version
                echo ""

                continue
            fi

            LICENSE_FILE="${LICENSE_FILES[$PACKAGES_LIST]}"
            LICENSE_OPTION=""
            if [ -n "$LICENSE_FILE" ] && [ -f "$LICENSE_FILE" ]; then
                LICENSE_OPTION="--net=host -v ${LICENSE_FILE}:${LICENSE_FILE}:ro"
            fi

            # #################################################################################################################
            # FUNCTIONAL TESTS
            # #################################################################################################################

            echo -n "Testing ${IMG}... "
            FUNCTIONAL_TEST_FAILED=0
            run_cmd_logged "${OUT}/${IMG}${STABLE_SUFFIX}_test.log" ${DOCKER} run ${LICENSE_OPTION} ${IMG} test
            if [ $? != 0 ]; then
                echo "FAIL [see ${OUT}/${IMG}${STABLE_SUFFIX}_test.log for more details]"
                echo "Reproduce with: ${REPRO_BUILD} && ${DOCKER} run ${LICENSE_OPTION} ${IMG} test"
                echo "or log into the container with: docker run --rm -it ${LICENSE_OPTION} --entrypoint /bin/bash ${IMG}"
                FUNCTIONAL_TEST_FAILED=1
                let FUNCTIONAL_FAILURES=FUNCTIONAL_FAILURES+1
                FUNCTIONAL_FAILED_IMAGES="${IMG} ${FUNCTIONAL_FAILED_IMAGES}"
                # Sending mail with log
                if [[ ! -s  ${OUT}/${IMG}${STABLE_SUFFIX}_test.log ]]; then
                    echo "No log output during the TEST phase" > "${OUT}/${IMG}${STABLE_SUFFIX}_test.log"
                fi
                sendError "Packages TEST failed for ${IMG} ${TAG}" "" "${OUT}/${IMG}${STABLE_SUFFIX}_test.log" "2"
                stop_on_failure run "${LICENSE_OPTION}"
            else
                echo "OK"
            fi

            if [ "$FUNCTIONAL_TEST_FAILED" -eq 0 ]; then

            # #################################################################################################################
            # LICENSE TEST: verify that the package reports a valid license once the host license file is
            # mounted in the container (skipped when no license file is found for the package).
            # #################################################################################################################

            echo -n "License check ${IMG}... "
            if [ -n "$LICENSE_FILE" ] && [ -f "$LICENSE_FILE" ]; then
                run_cmd_logged "${OUT}/${IMG}${STABLE_SUFFIX}_license.log" ${DOCKER} run ${LICENSE_OPTION} ${IMG} license-check
                if [ $? != 0 ]; then
                    echo "FAIL [see ${OUT}/${IMG}${STABLE_SUFFIX}_license.log for more details]"
                    echo "Reproduce with: ${REPRO_BUILD} && ${DOCKER} run ${LICENSE_OPTION} ${IMG} license-check"
                    echo "or log into the container with: docker run --rm -it ${LICENSE_OPTION} --entrypoint /bin/bash ${IMG}"
                    let LICENSE_FAILURES=LICENSE_FAILURES+1
                    LICENSE_FAILED_IMAGES="${IMG} ${LICENSE_FAILED_IMAGES}"
                    if [[ ! -s ${OUT}/${IMG}${STABLE_SUFFIX}_license.log ]]; then
                        echo "No log output during the LICENSE CHECK phase" > "${OUT}/${IMG}${STABLE_SUFFIX}_license.log"
                    fi
                    sendError "Packages LICENSE CHECK failed for ${IMG} ${TAG}" "" "${OUT}/${IMG}${STABLE_SUFFIX}_license.log" "2"
                    stop_on_failure run "${LICENSE_OPTION}"
                else
                    echo "OK"
                fi
            else
                echo "SKIPPED ($LICENSE_FILE not present)"
            fi

            # #################################################################################################################
            # LICENSE MANAGER TEST: verify that the package reports a valid license once the host License Manager
            # client configuration file is mounted in the container (skipped when no config file is found on the host).
            # #################################################################################################################

            case "$PACKAGES_LIST" in
                ntopng|nprobe|cento|n2disk)
                    echo -n "License manager check ${IMG}... "
                    LICENSE_MGR_FILE="/usr/share/ntop/etc/license-manager-client-${PACKAGES_LIST}.conf"
                    LICENSE_MGR_OPTION="--net=host -v ${LICENSE_MGR_FILE}:${LICENSE_MGR_FILE}:ro -v ${LICENSE_MGR_CERT}:${LICENSE_MGR_CERT}:ro"
                    if [ ! -f "$LICENSE_MGR_CERT" ]; then
                        echo "SKIPPED ($LICENSE_MGR_CERT not present)"
                    elif [ -f "$LICENSE_MGR_FILE" ]; then
                        run_cmd_logged "${OUT}/${IMG}${STABLE_SUFFIX}_license_mgr.log" ${DOCKER} run ${LICENSE_MGR_OPTION} ${IMG} license-mgr-check
                        if [ $? != 0 ]; then
                            echo "FAIL [see ${OUT}/${IMG}${STABLE_SUFFIX}_license_mgr.log for more details]"
                            echo "Reproduce with: ${REPRO_BUILD} && ${DOCKER} run ${LICENSE_MGR_OPTION} ${IMG} license-mgr-check"
                            echo "or log into the container with: docker run --rm -it ${LICENSE_MGR_OPTION} --entrypoint /bin/bash ${IMG}"
                            let LICENSE_MGR_FAILURES=LICENSE_MGR_FAILURES+1
                            LICENSE_MGR_FAILED_IMAGES="${IMG} ${LICENSE_MGR_FAILED_IMAGES}"
                            if [[ ! -s ${OUT}/${IMG}${STABLE_SUFFIX}_license_mgr.log ]]; then
                                echo "No log output during the LICENSE MANAGER CHECK phase" > "${OUT}/${IMG}${STABLE_SUFFIX}_license_mgr.log"
                            fi
                            sendError "Packages LICENSE MANAGER CHECK failed for ${IMG} ${TAG}" "" "${OUT}/${IMG}${STABLE_SUFFIX}_license_mgr.log" "2"
                            stop_on_failure run "${LICENSE_MGR_OPTION}"
                        else
                            echo "OK"
                        fi
                    else
                        echo "SKIPPED ($LICENSE_MGR_FILE not present)"
                    fi
                    ;;
            esac

            # #################################################################################################################
            # PCAP TEST: run the binary with a pcap file and check the exit status
            # #################################################################################################################

            case "$PACKAGES_LIST" in
                ntopng|nprobe|cento)
                    echo -n "Pcap check ${IMG}... "
                    run_cmd_logged "${OUT}/${IMG}${STABLE_SUFFIX}_pcap.log" ${DOCKER} run ${LICENSE_OPTION} ${IMG} pcap-test
                    if [ $? != 0 ]; then
                        echo "FAIL [see ${OUT}/${IMG}${STABLE_SUFFIX}_pcap.log for more details]"
                        echo "Reproduce with: ${REPRO_BUILD} && ${DOCKER} run ${LICENSE_OPTION} ${IMG} pcap-test"
                        echo "or log into the container with: docker run --rm -it ${LICENSE_OPTION} --entrypoint /bin/bash ${IMG}"
                        let PCAP_FAILURES=PCAP_FAILURES+1
                        PCAP_FAILED_IMAGES="${IMG} ${PCAP_FAILED_IMAGES}"
                        if [[ ! -s ${OUT}/${IMG}${STABLE_SUFFIX}_pcap.log ]]; then
                            echo "No log output during the PCAP TEST phase" > "${OUT}/${IMG}${STABLE_SUFFIX}_pcap.log"
                        fi
                        sendError "Packages PCAP TEST failed for ${IMG} ${TAG}" "" "${OUT}/${IMG}${STABLE_SUFFIX}_pcap.log" "2"
                        stop_on_failure run "${LICENSE_OPTION}"
                    else
                        echo "OK"
                    fi
                    ;;
            esac

            # #################################################################################################################
            # PCAP TEST WITH LICENSE MANAGER: run the binary against a pcap file (using the License Manager)
            # #################################################################################################################

            case "$PACKAGES_LIST" in
                ntopng|nprobe|cento)
                    echo -n "Pcap check (License Manager) ${IMG}... "
                    LICENSE_MGR_FILE="/usr/share/ntop/etc/license-manager-client-${PACKAGES_LIST}.conf"
                    LICENSE_MGR_OPTION="--net=host -v ${LICENSE_MGR_FILE}:${LICENSE_MGR_FILE}:ro -v ${LICENSE_MGR_CERT}:${LICENSE_MGR_CERT}:ro"
                    if [ ! -f "$LICENSE_MGR_CERT" ]; then
                        echo "SKIPPED ($LICENSE_MGR_CERT not present)"
                    elif [ -f "$LICENSE_MGR_FILE" ]; then
                        run_cmd_logged "${OUT}/${IMG}${STABLE_SUFFIX}_pcap_license_mgr.log" ${DOCKER} run ${LICENSE_MGR_OPTION} ${IMG} pcap-test-license-mgr
                        if [ $? != 0 ]; then
                            echo "FAIL [see ${OUT}/${IMG}${STABLE_SUFFIX}_pcap_license_mgr.log for more details]"
                            echo "Reproduce with: ${REPRO_BUILD} && ${DOCKER} run ${LICENSE_MGR_OPTION} ${IMG} pcap-test-license-mgr"
                            echo "or log into the container with: docker run --rm -it ${LICENSE_MGR_OPTION} --entrypoint /bin/bash ${IMG}"
                            let PCAP_LICENSE_MGR_FAILURES=PCAP_LICENSE_MGR_FAILURES+1
                            PCAP_LICENSE_MGR_FAILED_IMAGES="${IMG} ${PCAP_LICENSE_MGR_FAILED_IMAGES}"
                            if [[ ! -s ${OUT}/${IMG}${STABLE_SUFFIX}_pcap_license_mgr.log ]]; then
                                echo "No log output during the PCAP TEST (License Manager) phase" > "${OUT}/${IMG}${STABLE_SUFFIX}_pcap_license_mgr.log"
                            fi
                            sendError "Packages PCAP TEST (License Manager) failed for ${IMG} ${TAG}" "" "${OUT}/${IMG}${STABLE_SUFFIX}_pcap_license_mgr.log" "2"
                            stop_on_failure run "${LICENSE_MGR_OPTION}"
                        else
                            echo "OK"
                        fi
                    else
                        echo "SKIPPED ($LICENSE_MGR_FILE not present)"
                    fi
                    ;;
            esac

            # #################################################################################################################
            # VERSION TEST (dev packages only): verify that the version string contains today's date (YYMMDD)
            # #################################################################################################################

            if [ "$TAG" = "development" ]; then
                echo -n "Version check ${IMG}... "
                run_cmd_logged "${OUT}/${IMG}_version.log" ${DOCKER} run ${IMG} version-check
                if [ $? != 0 ]; then
                    echo "FAIL [see ${OUT}/${IMG}_version.log for more details]"
                    echo "Reproduce with: ${REPRO_BUILD} && ${DOCKER} run ${IMG} version-check"
                    echo "or log into the container with: docker run --rm -it --entrypoint /bin/bash ${IMG}"
                    let VERSION_FAILURES=VERSION_FAILURES+1
                    VERSION_FAILED_IMAGES="${IMG} ${VERSION_FAILED_IMAGES}"
                    if [[ ! -s ${OUT}/${IMG}_version.log ]]; then
                        echo "No log output during the VERSION CHECK phase" > "${OUT}/${IMG}_version.log"
                    fi
                    sendError "Packages VERSION CHECK failed for ${IMG} ${TAG}" "" "${OUT}/${IMG}_version.log" "2"
                    stop_on_failure run
                else
                    echo "OK"
                fi
            fi

            fi # ! FUNCTIONAL_TEST_FAILED

        fi
    done

    # Cleaning up created images/containers to make room on disk
    cleanup

done

if [ "$TESTS_RUN" -eq "0" ]; then
    sendError "${TAG} no tests were run" "No matching release/package combination found. Check -r and -p arguments." "" "2"
    exit 1
fi

if [ "$INSTALLATION_FAILURES" -ne "0" ]; then
    sendError "${TAG} packages INSTALLATION failed on $INSTALLATION_FAILURES images" "Unable to build docker images: ${INSTALLATION_FAILED_IMAGES}" "" "2"
else
    sendSuccess "${TAG} packages INSTALLATION completed successfully" "All docker images built correctly."
fi

if [ "$PRINT_VERSION" -eq 1 ]; then
    # No other test ran in this mode
    exit 0
fi

if [ "$FUNCTIONAL_FAILURES" -ne "0" ]; then
    sendError "${TAG} packages TEST failed on $FUNCTIONAL_FAILURES images" "Unable to TEST docker images: ${FUNCTIONAL_FAILED_IMAGES}" "" "2"
else
    sendSuccess "${TAG} packages TEST completed successfully" "All docker images test correctly."
fi

if [ "$LICENSE_FAILURES" -ne "0" ]; then
    sendError "${TAG} packages LICENSE CHECK failed on $LICENSE_FAILURES images" "License validation failed on: ${LICENSE_FAILED_IMAGES}" "" "2"
else
    sendSuccess "${TAG} packages LICENSE CHECK completed successfully" "All docker images report a valid license."
fi

if [ "$LICENSE_MGR_FAILURES" -ne "0" ]; then
    sendError "${TAG} packages LICENSE MANAGER CHECK failed on $LICENSE_MGR_FAILURES images" "License Manager validation failed on: ${LICENSE_MGR_FAILED_IMAGES}" "" "2"
else
    sendSuccess "${TAG} packages LICENSE MANAGER CHECK completed successfully" "All docker images report a valid License Manager license."
fi

if [ "$PCAP_FAILURES" -ne "0" ]; then
    sendError "${TAG} packages PCAP TEST failed on $PCAP_FAILURES images" "Unable to process the test pcap file on: ${PCAP_FAILED_IMAGES}" "" "2"
else
    sendSuccess "${TAG} packages PCAP TEST completed successfully" "All applicable docker images processed the test pcap file correctly."
fi

if [ "$PCAP_LICENSE_MGR_FAILURES" -ne "0" ]; then
    sendError "${TAG} packages PCAP TEST (License Manager) failed on $PCAP_LICENSE_MGR_FAILURES images" "Unable to process the test pcap file under the License Manager on: ${PCAP_LICENSE_MGR_FAILED_IMAGES}" "" "2"
else
    sendSuccess "${TAG} packages PCAP TEST (License Manager) completed successfully" "All applicable docker images processed the test pcap file correctly under the License Manager."
fi

if [ "$TAG" = "development" ]; then
    if [ "$VERSION_FAILURES" -ne "0" ]; then
        sendError "${TAG} packages VERSION CHECK failed on $VERSION_FAILURES images" "Version mismatch on: ${VERSION_FAILED_IMAGES}" "" "2"
    else
        sendSuccess "${TAG} packages VERSION CHECK completed successfully" "All docker images version check correctly."
    fi
fi

TOTAL_FAILURES=$((INSTALLATION_FAILURES + FUNCTIONAL_FAILURES + LICENSE_FAILURES + LICENSE_MGR_FAILURES + PCAP_FAILURES + PCAP_LICENSE_MGR_FAILURES + VERSION_FAILURES))
if [ "$TOTAL_FAILURES" -ne "0" ]; then
    FAILED_CHECKS=""
    [ "$INSTALLATION_FAILURES" -ne "0" ]      && FAILED_CHECKS="${FAILED_CHECKS}INSTALLATION(${INSTALLATION_FAILURES}) "
    [ "$FUNCTIONAL_FAILURES" -ne "0" ]        && FAILED_CHECKS="${FAILED_CHECKS}TEST(${FUNCTIONAL_FAILURES}) "
    [ "$LICENSE_FAILURES" -ne "0" ]           && FAILED_CHECKS="${FAILED_CHECKS}LICENSE(${LICENSE_FAILURES}) "
    [ "$LICENSE_MGR_FAILURES" -ne "0" ]       && FAILED_CHECKS="${FAILED_CHECKS}LICENSE_MGR(${LICENSE_MGR_FAILURES}) "
    [ "$PCAP_FAILURES" -ne "0" ]              && FAILED_CHECKS="${FAILED_CHECKS}PCAP(${PCAP_FAILURES}) "
    [ "$PCAP_LICENSE_MGR_FAILURES" -ne "0" ]  && FAILED_CHECKS="${FAILED_CHECKS}PCAP_LICENSE_MGR(${PCAP_LICENSE_MGR_FAILURES}) "
    [ "$VERSION_FAILURES" -ne "0" ]           && FAILED_CHECKS="${FAILED_CHECKS}VERSION(${VERSION_FAILURES}) "
    sendError "${TAG} packages OVERALL: ${TOTAL_FAILURES} failure(s)" "Failed checks: ${FAILED_CHECKS}" "" "2"
    sendDiscordTo "$SUMMARY_DISCORD_WEBHOOK" "${TAG} packages OVERALL: ${TOTAL_FAILURES} failure(s)" "Failed checks: ${FAILED_CHECKS}"
    exit 1
else
    sendSuccess "${TAG} packages OVERALL: all checks passed" "All images passed installation, test, license, and version checks."
fi

