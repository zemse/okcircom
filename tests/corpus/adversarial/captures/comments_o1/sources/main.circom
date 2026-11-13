pragma circom 2.2.3; // line comment after a pragma

/* block comment
   over lines */
template /* inline */ Comments() {
    signal input a; // trailing
    signal output /* between */ o;
    // o <== a + 1;
    o <== a * /* inside an expression */ a;
}

/** doc style */ component main = Comments();
