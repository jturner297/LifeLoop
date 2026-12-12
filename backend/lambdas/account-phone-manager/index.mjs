import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, GetCommand, PutCommand } from '@aws-sdk/lib-dynamodb';
import { createHandler } from './handler.mjs';

const ddb = DynamoDBDocumentClient.from(new DynamoDBClient({}));
const tableName = process.env.ACCOUNT_PHONES_TABLE;

export const handler = createHandler({
    async save(record) {
        if (!tableName) throw new Error('Missing ACCOUNT_PHONES_TABLE');
        await ddb.send(new PutCommand({ TableName: tableName, Item: record }));
    },
    async load(userID) {
        if (!tableName) throw new Error('Missing ACCOUNT_PHONES_TABLE');
        const { Item } = await ddb.send(new GetCommand({
            TableName: tableName, Key: { userID }, ConsistentRead: true,
        }));
        return Item;
    },
});
