// Renders UW Flow's own explore table component with what pg-gql answered to its
// `exploreAll` document, and reads the order the rows reach the table in.
// Copied into the front end's src by test/corpus/uwflow_client.py; not part of UW Flow.
import React from 'react';
import { createRoot } from 'react-dom/client';
import { act } from 'react-dom/test-utils';

const mockCaptured: { data: any[] } = { data: [] };

jest.mock('components/display/Table', () => ({
  __esModule: true,
  default: (props: any) => {
    mockCaptured.data = props.data;
    return null;
  },
}));
jest.mock('components/display/TabContainer', () => ({
  __esModule: true,
  default: ({ tabList }: any) => tabList[0].render(),
}));
jest.mock('../ExploreTableData', () => ({ courseColumns: [], profColumns: [] }));
jest.mock('../styles/SearchResults', () => ({
  ResultsError: () => null,
  SearchResultsContent: ({ children }: any) => children,
}));

// eslint-disable-next-line import/first
import SearchResults from '../SearchResults';

// eslint-disable-next-line @typescript-eslint/no-var-requires
const answer = JSON.parse(require('fs').readFileSync(process.env.PG_GQL_EXPLORE_ANSWER as string, 'utf8'));

const filters = (sortBy: string) => ({
  courseCodes: [true, true, true, true, true, true, true, true, true],
  numCourseRatings: 0,
  numProfRatings: 0,
  currentTerm: false,
  nextTerm: false,
  courseTaught: 0,
  hasRoomAvailable: false,
  hasOnlineSection: false,
  sortBy,
  exploreTab: 0,
});

const rowsSortedBy = (tab: number, sortBy: string) => {
  const container = document.createElement('div');
  const root = createRoot(container);
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  act(() => {
    root.render(
      <SearchResults
        query=""
        filterState={filters(sortBy)}
        setFilterState={() => undefined}
        error={false}
        exploreTab={tab}
        setExploreTab={() => undefined}
        profCourses={[]}
        loading={false}
        exploreAll
        data={answer.data}
      />,
    );
  });
  const rows = mockCaptured.data;
  act(() => root.unmount());
  return rows;
};

const numbers = (rows: any[], key: string) =>
  rows.filter((row) => row[key] !== null).map((row) => Number(row[key]));

describe('explore table with the answer of pg-gql', () => {
  it('answers rows to sort', () => {
    expect(answer.data.course_search_index.length).toBeGreaterThan(2);
  });

  it.each(['easy', 'useful', 'liked'])('sorts courses by %s the way it reads', (key) => {
    const ascending = numbers(rowsSortedBy(0, key), key);
    const descending = numbers(rowsSortedBy(0, `-${key}`), key);
    const sorted = [...ascending].sort((a, b) => a - b);
    // The table's own convention: its numbers run high to low when ascending is chosen.
    expect(ascending).toEqual([...sorted].reverse());
    expect(descending).toEqual(sorted);
  });

  it('puts rows without a rating last', () => {
    const values = rowsSortedBy(0, 'easy').map((row) => row.easy);
    const first = values.indexOf(null);
    if (first >= 0) expect(values.slice(first).every((v) => v === null)).toBe(true);
  });
});
