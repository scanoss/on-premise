#!/bin/bash

set -e # Exit immediately if a command exits with a non-zero status.

# Import configuration file
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/config.sh"

# WFP fingerprint of a known file, in resources/
TEST_FILE_NAME="file_match.wfp"

# Which API to test: the crc64 one (scanoss-services-api) when its service is
# installed, otherwise the md5 one (scanoss-go-api).
if [[ -f "/etc/systemd/system/${SERVICES_API_NAME}.service" ]]; then
    API_LABEL="$SERVICES_API_NAME (crc64)"
    API_BASE="http://localhost:${SERVICES_API_PORT}/v3"
    SCAN_PATH="/wfp/scan/direct"
    HEALTH_PATH="/health/ready"
    METRICS_PATH=""
else
    API_LABEL="scanoss-go-api (md5)"
    API_BASE="http://localhost:5443"
    SCAN_PATH="/scan/direct"
    HEALTH_PATH="/health-check"
    METRICS_PATH="/metrics/all"
fi

function verify_installation() {

    function scan_file() {

        echo "Performing a scan..."

        curl -X POST -F "file=@$SCRIPT_DIR/resources/$TEST_FILE_NAME" "${API_BASE}${SCAN_PATH}"
    

    }

    function service_status() {

        echo "Checking service status..."

        curl -X GET "${API_BASE}${HEALTH_PATH}"


    }

    function service_metrics() {

        echo "Checking service metrics..."

        if [[ -z "$METRICS_PATH" ]]; then
            echo "$API_LABEL has no metrics endpoint."
            return 0
        fi
        curl -X GET "${API_BASE}${METRICS_PATH}"

    }

    select DECISION in "Verify scanning feature" "Check API service status" "Check API service metrics" "Quit"; do
            case $DECISION in 
                "Verify scanning feature")
                    scan_file
                    ;;
                "Check API service status")
                    service_status 
                    ;;
                "Check API service metrics")
                    service_metrics
                    ;;
                "Quit")
                    echo "Exiting..."
                    break
                    ;;
                *)
                    echo "Invalid option"
                    ;;
            esac
        done

}

echo "Starting verification script for SCANOSS"
echo "API: $API_LABEL at $API_BASE"
echo ""


echo "Select options from the menu to verify different aspects of your environment"
echo "----------------------------------------------------------------------------"

verify_installation