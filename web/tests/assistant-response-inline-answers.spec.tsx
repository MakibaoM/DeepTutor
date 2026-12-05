import { render, screen } from "@testing-library/react";
import { expect, test, vi } from "vitest";

import AssistantResponse from "@/components/common/AssistantResponse";

vi.mock("@/components/common/MarkdownRenderer", () => ({
  default: ({ content }: { content: string }) => (
    <div data-testid="inline-prose">{content}</div>
  ),
}));

vi.mock("@/components/common/ModelThinkingCard", () => ({
  default: () => null,
}));

vi.mock("@/context/ReadingContext", () => ({
  useReading: () => ({ material: null }),
}));

vi.mock("@/features/chat/inline-answers/AnswerCard", () => ({
  AnswerCard: ({
    questionId,
    question,
  }: {
    questionId: string;
    question: string;
  }) => <div data-testid={`answer-card-${questionId}`} data-question={question} />,
}));

vi.mock("@/hooks/useSmoothStreamText", () => ({
  useSmoothStreamText: (content: string) => content,
}));

const content = [
  "Question one?",
  "[[answer:q1]]",
  "Question two?",
  "[[answer:q2]]",
].join("\n\n");

test("keeps each answer card below its question across a message identity update", () => {
  const { rerender } = render(<AssistantResponse content={content} />);

  const firstCard = screen.getByTestId("answer-card-q1");
  const secondCard = screen.getByTestId("answer-card-q2");
  const prose = screen.getAllByTestId("inline-prose");
  expect(prose).toHaveLength(2);
  expect(prose[0].textContent).toContain("Question one?");
  expect(prose[1].textContent).toContain("Question two?");
  expect(
    prose[0].compareDocumentPosition(firstCard) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  ).toBeTruthy();
  expect(
    firstCard.compareDocumentPosition(prose[1]) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  ).toBeTruthy();
  expect(
    prose[1].compareDocumentPosition(secondCard) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  ).toBeTruthy();

  // The message id is assigned after streaming, but it must not change the
  // card's identity or move it below the rest of the answer.
  rerender(<AssistantResponse content={content} messageId={7} />);
  expect(screen.getByTestId("answer-card-q1")).toBe(firstCard);
  expect(screen.getByTestId("answer-card-q2")).toBe(secondCard);
});
