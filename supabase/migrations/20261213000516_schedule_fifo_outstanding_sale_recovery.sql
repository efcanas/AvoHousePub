-- Retry only evidence-backed outstanding FIFO quantities after cancellations or delayed purchases.
select cron.schedule('avohouse_fifo_recover_shortages','* * * * *',$job$select private.avohouse_fifo_recover_shortages(null,100);$job$);
