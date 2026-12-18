use laravel::db::Transaction;

pub async fn migrate(_tx: &mut Transaction<'_>) -> laravel::Result<()> {
    Err(laravel::Error::msg("This migration fails on purpose."))
}
