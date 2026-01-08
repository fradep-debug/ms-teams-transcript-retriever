import hmac
import hashlib


def create_derived_secret(client_secret: str, identifier: str) -> str:
    """
    Creates a derived secret from client_secret and an identifier.
    This is a stateless operation - no storage needed.
    
    Args:
        client_secret: The application's client secret (used as HMAC key)
        identifier: A unique identifier (e.g., resource URL, subscription ID)
    
    Returns:
        A hexadecimal string representing the derived secret
    """
    h = hmac.new(client_secret.encode('utf-8'), identifier.encode('utf-8'), hashlib.sha256)
    return h.hexdigest()


def check_derived_secret(client_secret: str, identifier: str, derived_secret_to_check: str) -> bool:
    """
    Verifies that a derived secret matches the expected value.
    
    Args:
        client_secret: The application's client secret (used as HMAC key)
        identifier: The identifier used when creating the secret
        derived_secret_to_check: The secret to verify
    
    Returns:
        True if the derived secret is valid, False otherwise
    """
    expected = create_derived_secret(client_secret, identifier)
    return hmac.compare_digest(expected, derived_secret_to_check)
