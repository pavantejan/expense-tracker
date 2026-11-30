// Sample documents for import tests (synthetic data).

const String hdfcCsv = '''
HDFC BANK Ltd.,,,,,,
Statement of account,,,,,,
Date,Narration,Chq./Ref.No.,Value Dt,Withdrawal Amt.,Deposit Amt.,Closing Balance
01/03/26,UPI-SWIGGY-swiggy@icici-ICIC0000001-612345678901-Food,0000612345678901,01/03/26,450.00,,"49,550.00"
02/03/26,NEFT CR-ACME CORP-SALARY MAR,N062260001,02/03/26,,"75,000.00","1,24,550.00"
05/03/26,"POS 4111111111111111 AMAZON, BANGALORE",0000000001,05/03/26,"1,299.50",,"1,23,250.50"
,Opening Balance,,,,,"50,000.00"
''';

const String cardStatementText = '''
HDFC Bank Credit Card Statement
Card No: 4893 XXXX XXXX 1234
Statement Date: 15/03/2026
Statement Period: 16/02/2026 to 15/03/2026
Payment Due Date: 05/04/2026
Total Amount Due: Rs. 12,345.67
Minimum Amount Due: Rs. 620.00
Credit Limit 1,00,000.00
Available Credit Limit 87,654.33
Date Transaction Details Amount
18/02/2026 SWIGGY BANGALORE 450.00
20/02/2026 AMAZON PAY INDIA 2,999.00
25/02/2026 PAYMENT RECEIVED - THANK YOU 5,000.00 Cr
01/03/2026 IRCTC TICKET 1,450.50
''';

const String upiReceipt = '''
Payment Successful
₹ 1,250
Paid to Ramesh Kirana Store
on 12 Mar 2026, 10:42 AM
UPI Transaction ID: 412345678901
From: HDFC Bank XXXX1234
''';

const String bankText = '''
State Bank of India
Account Statement
Account Number: XXXXXXX5678
Opening Balance 10,000.00
01-03-2026 ATM WDL 2,000.00 8,000.00
03-03-2026 NEFT CR SALARY 50,000.00 58,000.00
04-03-2026 ELECTRICITY BILL 1,200.00 56,800.00
Closing Balance 56,800.00
''';
