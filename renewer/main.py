"""Cloud Function to renew Microsoft Graph subscriptions periodically."""

import asyncio
from datetime import datetime, timedelta, timezone
import os
import logging

import functions_framework
from flask import jsonify
from azure.identity.aio import ClientSecretCredential
from msgraph_beta import GraphServiceClient
from msgraph_beta.generated.models.subscription import Subscription
from secret_utils import create_derived_secret

logging.basicConfig(level=logging.INFO)

# Resources to subscribe to
SUBSCRIPTION_RESOURCES = [
    "communications/onlineMeetings/getAllTranscripts",
    "communications/adhocCalls/getAllTranscripts",
]


class SubscriptionRenewer:
    """Handles Microsoft Graph subscription renewal."""

    def __init__(self):
        """Initialize with credentials from environment."""
        self.client_id = os.environ["CLIENT_ID"]
        self.client_secret = os.environ["CLIENT_SECRET"]
        self.tenant_id = os.environ["TENANT_ID"]
        self.notification_url = os.environ["NOTIFICATION_URL"]

        if not all([self.client_id, self.client_secret, self.tenant_id, self.notification_url]):
            raise ValueError("Missing required environment variables.")

        credential = ClientSecretCredential(
            tenant_id=self.tenant_id,
            client_id=self.client_id,
            client_secret=self.client_secret,
        )
        self.graph_client = GraphServiceClient(
            credentials=credential,
            scopes=["https://graph.microsoft.com/.default"]
        )

    async def get_existing_subscription(self, resource_url: str):
        """Gets an existing subscription for a given resource."""
        try:
            subscriptions = await self.graph_client.subscriptions.get()
            if subscriptions is None or subscriptions.value is None:
                return None
            for subscription in subscriptions.value:
                if subscription.resource == resource_url:
                    return subscription
        except Exception as e:
            logging.error(f"Error getting subscriptions: {e}")
        return None

    async def create_or_renew_subscription(self, resource_url: str) -> dict:
        """Creates a new subscription or renews an existing one."""
        existing_subscription = await self.get_existing_subscription(resource_url)
        expiration_time = datetime.now(timezone.utc) + timedelta(hours=70)
        client_state = create_derived_secret(self.client_secret, resource_url)

        result_info = {"resource": resource_url, "success": False, "action": None}

        if existing_subscription and existing_subscription.id:
            # Renew existing subscription
            logging.info(f"Renewing subscription for {resource_url}...")
            subscription = Subscription(expiration_date_time=expiration_time)
            try:
                result = await self.graph_client.subscriptions.by_subscription_id(
                    existing_subscription.id
                ).patch(body=subscription)
                if result:
                    logging.info(f"Subscription renewed: {result.id}, expires: {result.expiration_date_time}")
                    result_info.update({
                        "success": True,
                        "action": "renewed",
                        "subscription_id": result.id,
                        "expiration": str(result.expiration_date_time),
                    })
            except Exception as e:
                logging.error(f"Error renewing subscription: {e}")
                result_info["error"] = str(e)
        else:
            # Create new subscription
            logging.info(f"Creating new subscription for {resource_url}...")
            subscription = Subscription(
                change_type="created",
                notification_url=self.notification_url,
                lifecycle_notification_url=self.notification_url,
                resource=resource_url,
                expiration_date_time=expiration_time,
                client_state=client_state,
            )
            try:
                result = await self.graph_client.subscriptions.post(body=subscription)
                if result:
                    logging.info(f"Subscription created: {result.id}, expires: {result.expiration_date_time}")
                    result_info.update({
                        "success": True,
                        "action": "created",
                        "subscription_id": result.id,
                        "expiration": str(result.expiration_date_time),
                    })
            except Exception as e:
                logging.error(f"Error creating subscription: {e}")
                result_info["error"] = str(e)

        return result_info

    async def renew_all_subscriptions(self) -> list:
        """Renew all configured subscriptions."""
        results = []
        for resource in SUBSCRIPTION_RESOURCES:
            result = await self.create_or_renew_subscription(resource)
            results.append(result)
        return results


async def _async_main():
    """Async entry point for subscription renewal."""
    renewer = SubscriptionRenewer()
    return await renewer.renew_all_subscriptions()


@functions_framework.http
def main(request):
    """HTTP Cloud Function entry point for subscription renewal.
    
    This function is triggered by Cloud Scheduler to periodically
    renew Microsoft Graph subscriptions.
    """
    logging.info("Starting subscription renewal...")
    
    try:
        results = asyncio.run(_async_main())
        
        # Check if all renewals succeeded
        all_success = all(r["success"] for r in results)
        
        if all_success:
            logging.info("All subscriptions renewed successfully.")
            return jsonify({
                "status": "success",
                "message": "All subscriptions renewed successfully",
                "results": results
            }), 200
        else:
            logging.warning("Some subscriptions failed to renew.")
            return jsonify({
                "status": "partial_failure",
                "message": "Some subscriptions failed to renew",
                "results": results
            }), 500
            
    except ValueError as e:
        logging.error(f"Configuration error: {e}")
        return jsonify({
            "status": "error",
            "message": str(e)
        }), 500
    except Exception as e:
        logging.error(f"Unexpected error: {e}")
        return jsonify({
            "status": "error",
            "message": f"Unexpected error: {str(e)}"
        }), 500
