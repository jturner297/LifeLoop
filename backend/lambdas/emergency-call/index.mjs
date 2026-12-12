import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, QueryCommand, UpdateCommand } from '@aws-sdk/lib-dynamodb';
import { ConnectClient, StartOutboundVoiceContactCommand } from '@aws-sdk/client-connect';

const ddb = DynamoDBDocumentClient.from(new DynamoDBClient({}));
const connect = new ConnectClient({ region: process.env.CONNECT_REGION });

export const handler = async ({ alertID }) => {
  // Claim the alert. Fails if it was canceled (or already dispatched).
  let alert;
  try {
    const r = await ddb.send(new UpdateCommand({
      TableName: process.env.ALERTS_TABLE,
      Key: { alertID },
      UpdateExpression: 'SET #s = :d, dispatchedAt = :t',
      ConditionExpression: '#s = :p',
      ExpressionAttributeNames: { '#s': 'status' },
      ExpressionAttributeValues: { ':d': 'DISPATCHED', ':p': 'PENDING', ':t': new Date().toISOString() },
      ReturnValues: 'ALL_NEW',
    }));
    alert = r.Attributes;
  } catch (e) {
    if (e.name === 'ConditionalCheckFailedException') {
      console.log(`Alert ${alertID} is not pending, no calls placed`);
      return { dispatched: false };
    }
    throw e;
  }

  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: process.env.CONTACTS_TABLE,
    KeyConditionExpression: 'groupCode = :g',
    ExpressionAttributeValues: { ':g': alert.groupCode },
  }));
  const contacts = Items.filter((c) => c.phoneNumber);
  console.log(`Found ${contacts.length} contact(s) for ${alert.groupCode}`);

  const message =
    `This is an emergency alert from Life Loop. ` +
    `${alert.displayName} may be having an emergency: ${alert.reason}. ` +
    `Please check on them right away. ` +
    `Again, ${alert.displayName}: ${alert.reason}.`;

  const results = await Promise.allSettled(
    contacts.map((c) =>
      connect.send(new StartOutboundVoiceContactCommand({
        InstanceId: process.env.CONNECT_INSTANCE_ID,
        ContactFlowId: process.env.CONNECT_FLOW_ID,
        SourcePhoneNumber: process.env.CONNECT_SOURCE_NUMBER,
        DestinationPhoneNumber: c.phoneNumber,
        Attributes: { message },
      }))
    )
  );
  results.forEach((r, i) => {
    if (r.status === 'rejected') console.error(`Call to ${contacts[i].phoneNumber} failed:`, r.reason);
    else console.log(`Call queued to ${contacts[i].phoneNumber}`);
  });

  return { dispatched: true, calls: contacts.length };
}